import { Data, Effect, Function, Option, Redacted } from 'effect';
import { CryptoError, Mac, Signature } from 'effect/crypto';
import { Base64 } from 'effect/encoding';

// --- [VALUES] --------------------------------------------------------------------------

const encoder = new TextEncoder();

// --- [TYPES] ---------------------------------------------------------------------------

type Hash = (content: Uint8Array) => Effect.Effect<Uint8Array, CryptoError.CryptoError>;

class SigningKey extends Data.Class<{
    readonly label: string;
    readonly sign?: Hash;
    readonly check: (content: Uint8Array) => Effect.Effect<(signature: Uint8Array) => Effect.Effect<boolean, CryptoError.CryptoError>, CryptoError.CryptoError>;
    readonly answerChallenge?: (challenge: string) => Effect.Effect<string, CryptoError.CryptoError>;
}> {
    static readonly invalidKeyError = (description: string, cause?: unknown) => new CryptoError.CryptoError({ module: 'SigningKey', method: 'load', reason: new CryptoError.InvalidKey({ description, cause }) });

    static readonly macKey = Effect.fnUntraced(function* (algorithm: Mac.Algorithm, secret: Redacted.Redacted<string> | Mac.Key) {
        const key = Mac.isKey(secret) ? secret : yield* Mac.key(algorithm, encoder.encode(Redacted.value(secret)));
        return key.algorithm.name === algorithm.name ? key : yield* SigningKey.invalidKeyError(`expected ${algorithm.name} key, received ${key.algorithm.name}`);
    });

    static readonly symmetric = (label: string, sign: Hash) => new SigningKey({ label, sign, check: (content) => Effect.map(sign(content), (expected) => (signature) => Effect.succeed(Mac.timingSafeEqual(signature, expected))) });

    static readonly mac = (label: string, key: Mac.Key): Effect.Effect<SigningKey, never, Mac.Mac> => Mac.Mac.useSync((mac) => SigningKey.symmetric(label, (content) => mac.sign(key, content)));

    static readonly ed25519 = Effect.fnUntraced(function* (label: string, key: Signature.PrivateKey<Signature.Ed25519> | Signature.PublicKey<Signature.Ed25519>, hash: Hash = Effect.succeed) {
        const signer = yield* Signature.Signature;
        const publicKey = Signature.isPrivateKey(key) ? yield* signer.publicKeyOf(key) : key;
        return new SigningKey({ label, ...(Signature.isPrivateKey(key) && { sign: (content: Uint8Array) => Effect.flatMap(hash(content), (data) => signer.sign(key, data)) }), check: (content) => Effect.map(hash(content), (data) => (signature) => signer.verify(publicKey, signature, data)) });
    });

    withEndpointKey(material: Effect.Effect<Uint8Array, CryptoError.CryptoError>): Effect.Effect<SigningKey, CryptoError.CryptoError, Mac.Mac> {
        return Effect.gen({ self: this }, function* () {
            const mac = yield* Mac.Mac;
            const signUnder = (secret: Uint8Array, text: string) => Effect.flatMap(Mac.key(Mac.hmacSha256, secret), (key) => mac.sign(key, encoder.encode(text)));
            const root = yield* material.pipe(Effect.asSome, Effect.catchReason('CryptoError', 'NotExtractable', Function.constant(Effect.succeedNone)));
            return Option.match(root, {
                onNone: () => this,
                onSome: (secret) =>
                    new SigningKey({
                        ...this,
                        answerChallenge: (challenge) =>
                            signUnder(secret, 'wev-v1').pipe(
                                Effect.flatMap((verificationKey) => signUnder(verificationKey, challenge)),
                                Effect.map((tag) => `${this.label},${Base64.encode(tag)}`),
                            ),
                    }),
            });
        });
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { SigningKey };
