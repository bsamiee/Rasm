import { HttpError } from '@rasm/http/errors';
import { bodyBytes } from '@rasm/http/message/body-bytes';
import { Array, Bytes, Cause, Data, DateTime, Duration, Effect, Function, Option, Record, Redacted, Result, Schema, SchemaTransformation, String } from 'effect';
import { type CryptoError, Digest, Mac, SecureRandom, Signature } from 'effect/crypto';
import { Base64, type EncodingError, Hex } from 'effect/encoding';
import { Headers, HttpClientRequest, HttpServerRequest } from 'effect/http';
import { SchemeKey } from '#/signing/key';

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
interface KeyLoader<in K, out R> {
    load(key: K): Effect.Effect<SchemeKey, CryptoError.CryptoError, R>;
}
interface Signed {
    readonly nonce: string | undefined;
    readonly issued: Option.Option<DateTime.Utc>;
    readonly content: Uint8Array;
    readonly signatures: readonly { readonly label: string | undefined; readonly bytes: Uint8Array }[];
    readonly credentialInUrl: boolean;
}
interface HmacOptions {
    readonly label?: string | undefined;
    readonly algorithm?: Mac.Algorithm | undefined;
    readonly encoding?: ByteEncoding | undefined;
    readonly separator?: string | undefined;
    readonly idHeader?: string | undefined;
    readonly timestamp?: Scheme<never, unknown>['timestamp'];
    readonly content?: Scheme<never, unknown>['content'];
}

class HmacKeys extends Data.Class<{ readonly label: string; readonly algorithm: Mac.Algorithm }> {
    load(key: Secret | Mac.Key) {
        return Effect.flatMap(SchemeKey.macKey(this.algorithm, key), (held) => SchemeKey.mac(this.label, held));
    }
}

class Ed25519Keys extends Data.Class<{ readonly label: string; readonly encoding: ByteEncoding }> {
    load(key: Secret | Ed25519Key) {
        return Effect.flatMap(Redacted.isRedacted(key) ? Effect.flatMap(decodeWith(this.encoding, Redacted.value(key)), (bytes) => Signature.publicKey(Signature.ed25519, bytes)) : Effect.succeed(key), (held) => SchemeKey.ed25519(this.label, held));
    }
}

class PrehashedKeys extends Data.Class<{ readonly endpointId: string }> {
    load(key: Secret | Ed25519Key) {
        return Effect.gen({ self: this }, function* () {
            const held = Redacted.isRedacted(key) ? yield* decodeStandardKey(Redacted.value(key)) : key;
            const [digest, signer] = yield* Effect.all([Digest.Digest, Signature.Signature]);
            const ed25519 = Mac.isKey(held) ? yield* SchemeKey.invalid(`expected ${keyPrefixes.private} private or ${keyPrefixes.public} public key, received shared secret`) : held;
            const publicKey = Signature.isPrivateKey(ed25519) ? yield* signer.publicKeyOf(ed25519) : ed25519;
            const loaded = yield* SchemeKey.ed25519('v2a', ed25519, (content) => digest.digest(Digest.sha256, content));
            return yield* loaded.challengedBy(Effect.map(Signature.toBytes(publicKey), (bytes) => Bytes.concat([bytes, encoder.encode(`.${this.endpointId}`)])));
        });
    }
}

class TokenKeys extends Data.Class<{ readonly label: string }> {
    load(token: Secret): Effect.Effect<SchemeKey, CryptoError.CryptoError> {
        const bytes = encoder.encode(Redacted.value(token));
        return bytes.length === 0 ? SchemeKey.invalid('token must not be empty') : Effect.succeed(new SchemeKey({ label: this.label, sign: () => Effect.succeed(bytes), verify: (sent) => Effect.succeed(Mac.timingSafeEqual(sent, bytes)) }));
    }
}

const standardKeys: KeyLoader<Secret | Mac.Key | Ed25519Key, Mac.Mac | Signature.Signature> = {
    load: Effect.fnUntraced(function* (key) {
        const held = Redacted.isRedacted(key) ? yield* decodeStandardKey(Redacted.value(key)) : key;
        return yield* Mac.isKey(held)
            ? SchemeKey.macKey(Mac.hmacSha256, held).pipe(
                  Effect.flatMap((shared) => SchemeKey.mac('v1', shared)),
                  Effect.flatMap((loaded) => loaded.challengedBy(Mac.toBytes(held))),
              )
            : SchemeKey.ed25519('v1a', held);
    }),
};

class Scheme<in K, out R> extends Data.Class<{
    readonly signatureHeader: string;
    readonly entries?: { readonly separator?: string | undefined; readonly valueSeparator: string } | undefined;
    readonly id?: { readonly header: string; readonly signed: boolean } | undefined;
    readonly timestamp?: { readonly header: string } | { readonly entry: string } | undefined;
    readonly content?: { readonly separator?: string | undefined; readonly prefix?: string | undefined } | undefined;
    readonly encoding: ByteEncoding;
    readonly queryParam?: string | undefined;
    readonly keys: KeyLoader<K, R>;
}> {
    // --- [CONVENTIONS]

    static readonly prefixed = (prefix: string) => new Scheme({ signatureHeader: `${prefix}-signature`, entries: { separator: ' ', valueSeparator: ',' }, id: { header: `${prefix}-id`, signed: true }, timestamp: { header: `${prefix}-timestamp` }, encoding: Base64, keys: standardKeys });

    static readonly standard = Scheme.prefixed('webhook');

    static readonly standardAsymmetric = (endpointId: string) => {
        const id = Result.getOrThrow(
            Result.liftPredicate(
                endpointId,
                (text) => /^[^.]+$/v.test(text),
                () => new Cause.IllegalArgumentError('endpointId must not be empty or contain "."'),
            ),
        );
        return new Scheme({ ...Scheme.standard, content: { prefix: id }, keys: new PrehashedKeys({ endpointId: id }) });
    };

    static readonly hmac = (signatureHeader: string, { label = '', algorithm = Mac.hmacSha256, encoding = Hex, separator = ',', idHeader, timestamp, content }: HmacOptions = {}) =>
        new Scheme({ signatureHeader, entries: label === '' ? undefined : { separator, valueSeparator: '=' }, id: idHeader === undefined ? undefined : { header: idHeader, signed: false }, timestamp, content, encoding, keys: new HmacKeys({ label, algorithm }) });

    static readonly ed25519 = (signatureHeader: string, { label = '', encoding = Hex, separator = ',', idHeader, timestamp, content }: Omit<HmacOptions, 'algorithm'> = {}) =>
        new Scheme({ ...Scheme.hmac(signatureHeader, { label, encoding, separator, idHeader, timestamp, content }), keys: new Ed25519Keys({ label, encoding }) });

    static readonly token = (signatureHeader: string, { label = '', idHeader, queryParam }: { readonly label?: string | undefined; readonly idHeader?: string | undefined; readonly queryParam?: string | undefined } = {}) =>
        new Scheme({ signatureHeader, entries: label === '' ? undefined : { valueSeparator: ' ' }, id: idHeader === undefined ? undefined : { header: idHeader, signed: false }, encoding: textEncoding, queryParam, keys: new TokenKeys({ label }) });

    static readonly bearer = Scheme.token('authorization', { label: 'Bearer', queryParam: 'access_token' });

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

    loadSigner(secrets: Array.NonEmptyReadonlyArray<K>) {
        return Effect.gen({ self: this }, function* () {
            const keys = yield* Effect.forEach(secrets, (secret) => Effect.flatMap(this.keys.load(secret), ({ sign, ...key }) => (sign === undefined ? SchemeKey.invalid('expected shared secret or private key, received public key') : Effect.succeed({ ...key, sign }))));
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

    loadVerifier(secrets: Array.NonEmptyReadonlyArray<K>) {
        return Effect.map(
            Effect.forEach(secrets, (secret) => this.keys.load(secret)),
            (keys) => ({
                verify: Effect.fnUntraced({ self: this }, function* (request: HttpServerRequest.HttpServerRequest, { tolerance = Duration.minutes(5) }: { readonly tolerance?: Duration.Duration | undefined } = {}) {
                    const { signatureHeader } = this;
                    const body = new Uint8Array(yield* request.arrayBuffer);
                    const { nonce, issued, content, signatures, credentialInUrl } = yield* Effect.fromResult(Option.match(Headers.get(request.headers, signatureHeader), { onSome: (header) => this.#read(request.headers, header, body), onNone: () => this.#readUrl(request, body) }));
                    const candidates = Array.cartesian(keys, signatures).filter(([key, { label }]) => label === undefined || label === key.label.toLowerCase());
                    yield* Effect.flatMap(
                        Effect.findFirst(candidates, ([key, { bytes }]) => key.verify(bytes, content)),
                        Effect.fromOption(() => HttpError.of({ _tag: 'Mismatch' }, signatureHeader)),
                    );
                    yield* HttpError.rejectStale(signatureHeader, tolerance, { issued });
                    return { parameters: { nonce }, credentialInUrl };
                }),
                answerChallenge: keys.find(({ answerChallenge }) => answerChallenge !== undefined)?.answerChallenge,
            }),
        );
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
                const [subject, text] = 'header' in field ? [field.header, headers[field.header]] : [this.signatureHeader, entries.findLast(({ label }) => label === field.entry)?.value];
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

const decodeEpochSeconds = Schema.decodeResult(Schema.String.check(Schema.isPattern(/^\d+$/v)).pipe(Schema.decodeTo(Schema.FiniteFromString), Schema.decodeTo(Scheme.EpochSeconds)));

const decodeWith = (encoding: ByteEncoding, text: string) => Effect.mapError(Effect.fromResult(encoding.decode(text)), (cause) => SchemeKey.invalid('key text is malformed', cause));

const decodeStandardKey = (text: string): Effect.Effect<Mac.Key | Ed25519Key, CryptoError.CryptoError> => {
    const [kind, prefix] = Option.getOrElse(
        Record.findFirst(keyPrefixes, (candidate) => text.startsWith(candidate)),
        () => ['shared', ''] as const,
    );
    return Effect.flatMap(decodeWith(Base64, text.slice(prefix.length)), (bytes): Effect.Effect<Mac.Key | Ed25519Key, CryptoError.CryptoError> =>
        ({ shared: () => Mac.key(Mac.hmacSha256, bytes), private: () => Signature.privateKey(Signature.ed25519, bytes), public: () => Signature.publicKey(Signature.ed25519, bytes) })[kind](),
    );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Scheme };
