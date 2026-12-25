import { HttpError } from '@rasm/http/errors';
import { bodyBytes } from '@rasm/http/message/body-bytes';
import { type Array, Cause, Data, DateTime, Duration, Effect, Equal, Match, Option, Predicate, Record, Redacted, Result, Schema, UndefinedOr } from 'effect';
import { type CryptoError, Digest, Mac, type Signature } from 'effect/crypto';
import { Base64Url, type Hex } from 'effect/encoding';
import { Headers, HttpClientRequest, type HttpServerRequest } from 'effect/http';
import { type JoseError, Jwk, Jwks, Jwt } from 'effect/jose';
import { SigningKey } from '#/signing/key';

// --- [VALUES] --------------------------------------------------------------------------

const refusals: Partial<Record.ReadonlyRecord<JoseError.JoseErrorReason['_tag'], HttpError['reason']>> = {
    InvalidToken: { _tag: 'Unsigned' },
    AlgorithmNotAllowed: { _tag: 'Mismatch' },
    AmbiguousKey: { _tag: 'Mismatch' },
    ClaimValidationFailed: { _tag: 'Mismatch' },
    KeyNotFound: { _tag: 'Mismatch' },
    SignatureVerificationFailed: { _tag: 'Mismatch' },
};

// --- [TYPES] ---------------------------------------------------------------------------

type KeySource = Redacted.Redacted<string> | Jwk.PrivateKey | Jwk.PublicKey | Jwks.Jwks['Service'];
type Check = (token: string, options: Jwt.VerifyWithKeySetOptions) => Effect.Effect<Jwt.Verified<Schema.JsonObject>, Jwt.JwtError, Mac.Mac | Signature.Signature>;

class JwtScheme extends Data.Class<{
    readonly header?: string | undefined;
    readonly algorithms?: readonly Jwk.AsymmetricAlgorithm[] | undefined;
    readonly issuer?: string | undefined;
    readonly audience?: string | undefined;
    readonly subject?: string | undefined;
    readonly claims?: Schema.JsonObject | undefined;
    readonly digest?: { readonly claim: string; readonly encoding: Pick<typeof Hex, 'encode' | 'decode'> } | undefined;
}> {
    loadSigner([secret]: Array.NonEmptyReadonlyArray<KeySource>) {
        const { header = 'authorization', issuer, audience, subject, claims, digest: digestClaim } = this;
        return Effect.gen(function* () {
            const [context, { digest }, key] = yield* Effect.all([Effect.context<Mac.Mac | Signature.Signature>(), Digest.Digest, loadSigningKey(secret)]);
            const fixedClaims = { ...claims, ...Record.getSomes(Record.map({ iss: issuer, aud: audience, sub: subject }, Option.fromUndefinedOr)) };
            return {
                sign: Effect.fnUntraced(
                    function* (request: HttpClientRequest.HttpClientRequest, { nonce }: { readonly nonce: string }) {
                        const [now, body] = yield* Effect.all([DateTime.now, Effect.flatMap(bodyBytes(request.body), (bytes) => digest(Digest.sha256, bytes))]);
                        const token = yield* Jwt.sign(Schema.JsonObject, { ...fixedClaims, ...(digestClaim && { [digestClaim.claim]: digestClaim.encoding.encode(body) }), iat: DateTime.toEpochSeconds(now), jti: nonce }, key).pipe(Effect.provideContext(context));
                        return HttpClientRequest.setHeader(request, header, `${header === 'authorization' ? 'Bearer ' : ''}${Redacted.value(token)}`);
                    },
                    Effect.catchTags({ JoseError: ({ reason }) => new Cause.IllegalArgumentError(reason._tag), SchemaError: ({ message }) => new Cause.IllegalArgumentError(message) }),
                ),
            };
        });
    }

    loadVerifier(secrets: Array.NonEmptyReadonlyArray<KeySource>) {
        const { header = 'authorization', algorithms = Jwk.AsymmetricAlgorithm.literals, issuer, audience, subject, claims: requiredClaims = {}, digest: digestClaim } = this;
        return Effect.gen(function* () {
            const [context, { digest }, checks] = yield* Effect.all([Effect.context<Mac.Mac | Signature.Signature>(), Digest.Digest, Effect.forEach(secrets, loadCheck)]);
            const mismatch = (cause?: unknown) => HttpError.of({ _tag: 'Mismatch' }, header, cause);
            const matchesDigest = (body: ArrayBuffer, claim: Schema.Json | undefined, { decode }: Pick<typeof Hex, 'decode'>) =>
                Effect.map(digest(Digest.sha256, new Uint8Array(body)), (actual) => Predicate.isString(claim) && Result.match(decode(claim), { onFailure: () => false, onSuccess: (expected) => Mac.timingSafeEqual(actual, expected) }));
            return {
                verify: Effect.fnUntraced(function* (request: HttpServerRequest.HttpServerRequest, { tolerance = Duration.minutes(5) }: { readonly tolerance?: Duration.Duration | undefined } = {}) {
                    const credentials = yield* Effect.fromOption(Headers.get(request.headers, header), () => HttpError.of({ _tag: 'Unsigned' }, header));
                    const token = credentials.replace(/^bearer\s+/iv, '');
                    const { claims, registeredClaims } = yield* Effect.firstSuccessOf(checks.map((check) => check(token, { algorithms, issuer, audience, subject }))).pipe(
                        Effect.provideContext(context),
                        Effect.catchTags({ JoseError: (error) => UndefinedOr.match(refusals[error.reason._tag], { onUndefined: () => Effect.fail(error), onDefined: (reason) => Effect.fail(HttpError.of(reason, header, error)) }), SchemaError: (error) => mismatch(error) }),
                    );
                    const hasRequiredClaims = Record.every(requiredClaims, (value, name) => Equal.equals(claims[name], value));
                    yield* hasRequiredClaims && (digestClaim === undefined || (yield* matchesDigest(yield* request.arrayBuffer, claims[digestClaim.claim], digestClaim.encoding))) ? Effect.void : mismatch();
                    const issued = yield* registeredClaims.exp === undefined ? Effect.fromOption(Option.fromUndefinedOr(registeredClaims.iat), () => mismatch()).pipe(Effect.map(DateTime.fromEpochSeconds), Effect.asSome) : Effect.succeedNone;
                    yield* HttpError.rejectStale(header, tolerance, { issued });
                    return { parameters: {} };
                }),
            };
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const loadSecret = (secret: Redacted.Redacted<string>) => Jwk.importSecret(Redacted.make({ kty: 'oct', k: Base64Url.encode(Redacted.value(secret)) } as const), 'HS256').pipe(Effect.mapError((cause) => SigningKey.invalidKeyError('expected secret of at least 32 bytes', cause)));

const loadSigningKey = (secret: KeySource): Effect.Effect<Jwk.SigningKey, CryptoError.CryptoError> =>
    Match.value(secret).pipe(
        Match.withReturnType<Effect.Effect<Jwk.SigningKey, CryptoError.CryptoError>>(),
        Match.when(Redacted.isRedacted, loadSecret),
        Match.tag('PrivateKey', (key) => Effect.succeed(key)),
        Match.orElse(() => Effect.fail(SigningKey.invalidKeyError('expected shared secret or private key, received public keys'))),
    );

const loadCheck = (secret: KeySource): Effect.Effect<Check, CryptoError.CryptoError> =>
    Match.value(secret).pipe(
        Match.withReturnType<Effect.Effect<Check, CryptoError.CryptoError>>(),
        Match.when(Redacted.isRedacted, (text) => Effect.map(loadSecret(text), (key) => (token, options) => Jwt.verify(Schema.JsonObject, token, key, options))),
        Match.tag('PrivateKey', () => Effect.fail(SigningKey.invalidKeyError('expected shared secret or public keys, received private key'))),
        Match.tag('PublicKey', (key) => Effect.succeed((token, options) => Jwt.verify(Schema.JsonObject, token, key, options))),
        Match.orElse((keySet) => Effect.succeed((token, options) => Effect.provideService(Jwt.verifyWithKeySet(Schema.JsonObject, token, options), Jwks.Jwks, keySet))),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { JwtScheme };
