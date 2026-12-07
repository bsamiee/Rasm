# [SECURITY]

## [01]-[CRYPTO]

`effect/crypto` provides portable cryptographic services over WebCrypto, each taking an explicit algorithm value and algorithm-typed key:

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

`NodeCrypto.layer` provides every service on Node with zero dependencies (`NodeCrypto.layer<Service>` provides one); every `layerWebCrypto` except `Digest` and `Kdf` requires `SecureRandom.layerWebCrypto`, and `WebCrypto.layer(crypto)` overrides the `Crypto` instance:

```ts
const verified = Effect.fn('verified')(function* (secret: Uint8Array, signature: string, body: Uint8Array) {
    const [mac, key, tag] = yield* Effect.all([Mac.Mac, Mac.key(Mac.hmacSha256, secret), Effect.fromResult(Hex.decode(signature))]);
    return yield* mac.verify(key, tag, body);
});
```

Algorithm and key-format rules:
- `mac.verify` runs in constant time and returns `false` on wrong tag lengths; `Mac.timingSafeEqual` compares arbitrary byte slices
- `Mac.key` copies input bytes and fails empty keys with `CryptoError` reason `InvalidKey`
- `Signature.mlDsa44`, `mlDsa65`, and `mlDsa87` implement FIPS 204 post-quantum signatures; runtimes lacking WebCrypto ML-DSA fail `Unsupported`
- `Signature.privateKey` accepts 32-byte seeds for `ed25519` and `mlDsa*`; `signer.publicKeyOf(privateKey)` derives verifying keys
- Seeded `SecureRandom` reproduces Ed25519 and ML-DSA key pairs, while ML-DSA signatures remain hedged per call
- `KeyFormat.decodePublic` reads `spki`, `jwk`, or `pem(spki)`; `decodePrivate` reads `pkcs8`, `pkcs1`, `sec1`, or `jwk`; `encode` writes keys
- ML-DSA keys serialize via `KeyFormat.spki`, `pkcs8`, and `pem` alone (no JWK exists; PKCS#8 expanded keys reduce to 32-byte seeds)
- `Kdf.argon2id()` requires `NodeCrypto.layerKdf` (failing `Unsupported` on `Kdf.layerWebCrypto`)
- `Password.layer` requires `Kdf` and `SecureRandom` to produce PHC strings; check `needsRehash` after passing `verify` to upgrade parameters

## [02]-[TOKENS]

`effect/jose` (`Jwt`, `Jws`, `Jwe`, `Jwk`, `Jwks`, `JoseError`) handles compact JWS (`HS*`, `RS*`, `PS*`, `ES*`, `EdDSA`), compact `dir`/A256GCM JWE, key import/export, and schema-decoded JWTs. Enforce a token-length limit before verifying, decrypting, or decoding:

```ts
const verified = (token: string, issuer: string, audience: string) => Jwt.verifyWithKeySet(Claims, token, { issuer, audience, algorithms: ['RS256'] });

const KeySet = (url: string) =>
    Layer.mergeAll(
        Jwks.layerRemote({ url }).pipe(Layer.provide(FetchHttpClient.layer), Layer.provide(Layer.succeed(FetchHttpClient.RequestInit, { redirect: 'manual' }))),
        Signature.layerWebCrypto.pipe(Layer.provide(SecureRandom.layerWebCrypto)),
    );
```

`Claims` validates decoded claims and `url` points to the issuer JWKS endpoint:
- `algorithms` requires at least one accepted algorithm; `Jwks.layerRemote` accepts HTTP 200 alone while `redirect: 'manual'` blocks redirects
- Remote key sets refresh after `timeToLive` (10 minutes) and on unknown `kid` at most once per `cooldown` (30 seconds)
- Verification policies check `issuer`, `audience`, `subject`, `typ`, `clockTolerance`, `maxTokenAge`, and `requiredClaims` (`ClaimValidationFailed`)
- `Jwt.sign` and `Jwt.verify` accept single keys (`Jwk.importSecret(jwk, 'HS256')` reads `Mac`; asymmetric keys read `Signature`)
- `Jwks.layerLocal(keySet)` serves static key sets; `Jwt.decodeUnverified` reads headers for key selection alone, never authorization
- Seal opaque server-issued state in compact `dir` JWE tokens via `Jwk.generateSecret('dir')` and `Jwk.importSecret(secret, 'dir')` at layer build
- `Jwt.encrypt(Schema, claims, key)` returns `Redacted<string>` needing `Aead` and `SecureRandom`
- `Jwt.decrypt(Schema, sealed, key, { audience })` rejects mismatched `aud` claims and accepts a key resolver for rotation
