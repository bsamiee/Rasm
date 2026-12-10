# [SECURITY]

## [01]-[CRYPTO]

Each primitive is a service that takes an algorithm value, its key typed by that algorithm:

| [INDEX] | [PRIMITIVE]            | [SERVICE]                                                     | [KEY]                                  |
| :-----: | :--------------------- | :------------------------------------------------------------ | :------------------------------------- |
|  [01]   | Hash                   | `Digest` (`md5`, `sha1`, `sha256`, `sha384`, `sha512`)        | None                                   |
|  [02]   | Message tag            | `Mac` (`Mac.hmacSha256`)                                      | `Mac.key(algorithm, bytes)`            |
|  [03]   | Authenticated cipher   | `Aead` (`aes256Gcm`, `chacha20Poly1305`, `xchacha20Poly1305`) | `Aead.key(algorithm, bytes)`           |
|  [04]   | Unauthenticated cipher | `Cipher` (`Cipher.aes256Ctr`, `aes256Cbc`)                    | `Cipher.key(algorithm, bytes)`         |
|  [05]   | Key wrapping           | `KeyWrap` (`aes256Kw`, `rsaOaep`, `rsaOaepSha256`)            | `KeyWrap.key`, RSA key pair            |
|  [06]   | Signature              | `Signature` (`ed25519`, `ecdsa*`, `rsa*`, `mlDsa*`)           | `Signature.privateKey`, `publicKey`    |
|  [07]   | Shared secret          | `KeyAgreement` (`x25519`, `ecdh*`)                            | `KeyAgreement.privateKey`, `publicKey` |
|  [08]   | Key derivation         | `Kdf` (`hkdf*`, `pbkdf2*`, `argon2id()`)                      | Input bytes                            |
|  [09]   | Password storage       | `Password.layer({ algorithm })`                               | PHC string                             |
|  [10]   | Random bytes and ids   | `SecureRandom` (`uuidV7`, `ulid`, `bytes`)                    | None                                   |

`NodeCrypto.layer` provides every service on Node, and `layerWebCrypto` of each module on any host, most over `SecureRandom.layerWebCrypto`:

```ts
import { Effect } from 'effect';
import { Mac } from 'effect/crypto';
import { Hex } from 'effect/encoding';

const verifyBody = Effect.fn('verifyBody')(function* (secret: Uint8Array, signature: string, body: Uint8Array) {
    const mac = yield* Mac.Mac;
    const key = yield* Mac.key(Mac.hmacSha256, secret);
    const tag = yield* Effect.fromResult(Hex.decode(signature));
    return yield* mac.verify(key, tag, body);
});
```

- `mac.verify` runs in constant time, and `Mac.timingSafeEqual` compares other bytes
- Unusable keys fail with `CryptoError` reason `InvalidKey`, and algorithms a host lacks with `Unsupported`
- `Signature.mlDsa44`, `mlDsa65`, and `mlDsa87` are post-quantum signatures, hedged per call
- `Signature.privateKey` takes a 32-byte seed for `ed25519` and `mlDsa*`, and `signer.publicKeyOf(privateKey)` derives the verifying key
- `KeyFormat.decodePublic` reads `spki`, `jwk`, and `pem(spki)`, `decodePrivate` `pkcs8`, `pkcs1`, `sec1`, and `jwk`
- ML-DSA keys serialize as `KeyFormat.spki`, `pkcs8`, and `pem`, with no JWK form
- `Kdf.argon2id()` runs on `NodeCrypto.layerKdf`, as WebCrypto has no Argon2
- `Password.layer` stores PHC strings, and `needsRehash` after a passed `verify` upgrades old parameters

## [02]-[TOKENS]

`effect/jose` signs, verifies, and encrypts compact tokens, and decodes claims by schema. Token length has no limit, so a caller bounds it before a check:

```ts
import { Layer, Schema } from 'effect';
import { SecureRandom, Signature } from 'effect/crypto';
import { FetchHttpClient } from 'effect/http';
import { Jwks, Jwt } from 'effect/jose';

class Claims extends Schema.Opaque<Claims>()(Schema.Struct({ sub: Schema.NonEmptyString })) {}

const authenticate = (token: string, policy: { readonly issuer: string; readonly audience: string }) =>
    Jwt.verifyWithKeySet(Claims, token, { ...policy, algorithms: ['ES256'] });

const KeySet = (url: string) =>
    Layer.mergeAll(
        Jwks.layerRemote({ url }).pipe(
            Layer.provide(FetchHttpClient.layer),
            Layer.provide(Layer.succeed(FetchHttpClient.RequestInit, { redirect: 'manual' })),
        ),
        Signature.layerWebCrypto.pipe(Layer.provide(SecureRandom.layerWebCrypto)),
    );
```

- `algorithms` lists what a verifier accepts, and `redirect: 'manual'` keeps the key set on its own URL
- Remote key sets refresh after `timeToLive`, and on an unknown `kid` once per `cooldown`
- Policies also check `subject`, `typ`, `clockTolerance`, `maxTokenAge`, and `requiredClaims`, failing as `ClaimValidationFailed`
- `Jwt.sign` and `Jwt.verify` take one key, a secret from `Jwk.importSecret(jwk, 'HS256')` reading `Mac` and a key pair `Signature`
- `Jwks.layerLocal(keySet)` serves a fixed set, and `Jwt.decodeUnverified` reads a header to choose a key
- State a server hands to a client seals by `Jwt.encrypt(S, claims, key)` under a `'dir'` key from `Jwk.generateSecret('dir')`
- `Jwt.decrypt(S, sealed, key, { audience })` refuses another audience, and takes a key resolver for rotation
