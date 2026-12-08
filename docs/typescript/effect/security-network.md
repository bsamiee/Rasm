# [EFFECT_SECURITY_NETWORK]

WebCrypto primitives, post-quantum ML-DSA signatures, JOSE tokens, and IP/DNS networking over `effect/crypto`, `effect/jose`, and `effect/net` 4.2.1.

## [01]-[CRYPTO]

`effect/crypto` exports 13 modules backed by `WebCrypto` (portable across Node, browsers, Cloudflare Workers, Bun, and Deno):

| [INDEX] | [MODULE]       | [ROLE]                                                                                                        |
| :-----: | :------------- | :------------------------------------------------------------------------------------------------------------ |
|  [01]   | `WebCrypto`    | `Context.Reference` providing the SubtleCrypto implementation (`NodeCrypto`, `BrowserCrypto`)                 |
|  [02]   | `SecureRandom` | CSPRNG bytes, UUIDs, and URL-safe identifiers (replaces `uuid`, `ulid`, `nanoid`)                             |
|  [03]   | `Digest`       | SHA-256, SHA-384, and SHA-512 hashing (replaces `@noble/hashes`)                                              |
|  [04]   | `Mac`          | HMAC signing and constant-time verification                                                                   |
|  [05]   | `Aead`         | Authenticated encryption (AES-GCM, ChaCha20-Poly1305)                                                         |
|  [06]   | `Cipher`       | Symmetric block and stream ciphers (AES-CBC, AES-CTR)                                                         |
|  [07]   | `Kdf`          | Key derivation (HKDF, PBKDF2)                                                                                 |
|  [08]   | `Password`     | Password hashing and verification helpers                                                                     |
|  [09]   | `KeyAgreement` | Diffie-Hellman key exchange (X25519, ECDH)                                                                    |
|  [10]   | `KeyWrap`      | AES-KW symmetric key wrapping and unwrapping                                                                  |
|  [11]   | `Signature`    | Digital signatures: Ed25519, ECDSA, RSA-PSS, RSASSA-PKCS1-v1_5, and post-quantum ML-DSA                       |
|  [12]   | `KeyFormat`    | Key serialization (`spki`, `pkcs8`, `jwk`, `pkcs1`, `sec1`, `pem`, `decodePublic`, `decodePrivate`, `encode`) |
|  [13]   | `CryptoError`  | Tagged cryptographic failure error                                                                            |

Post-quantum ML-DSA (FIPS 204) and `KeyFormat` rules:
- `Signature.mlDsa44` (1312B pub, 2420B sig), `mlDsa65` (1952B, 3309B), and `mlDsa87` (2592B, 4627B) implement FIPS 204
- Ed25519 and ML-DSA private keys derive from 32-byte `SecureRandom` seeds; ML-DSA signatures are hedged and differ per call
- ML-DSA requires Node 24.7+ or Chrome 155+; Firefox and Safari lack WebCrypto ML-DSA support
- `KeyFormat.spki`, `pkcs8`, and `pem` encode/decode ML-DSA keys (no JWK exists; PKCS#8 expanded keys reduce to 32-byte seeds)
- Oxlint blocks `uuid`, `ulid`, `nanoid`, and `@noble/hashes`; use `SecureRandom` and `Digest` (or `node:crypto` `hash` on Node)

## [02]-[JOSE]

`effect/jose` exports 6 modules replacing the `jose` npm package (blocked by Oxlint):

| [INDEX] | [MODULE]    | [ROLE]                                                                |
| :-----: | :---------- | :-------------------------------------------------------------------- |
|  [01]   | `Jwt`       | JWT signing, claim validation (`iss`, `aud`, `exp`, `nbf`, skew)      |
|  [02]   | `Jws`       | Compact and general JSON Web Signatures                               |
|  [03]   | `Jwe`       | JSON Web Encryption content and key encryption                        |
|  [04]   | `Jwk`       | JSON Web Key schemas, thumbprints, and `effect/crypto` key conversion |
|  [05]   | `Jwks`      | Remote JWKS fetching, caching, key rotation, and kid lookup           |
|  [06]   | `JoseError` | Tagged JOSE verification, claim, and decrypt errors                   |

## [03]-[NETWORKING]

`effect/net` exports 6 modules for IP parsing, CIDR math, hostnames, and DNS resolution:

| [INDEX] | [MODULE]          | [ROLE]                                                                                        |
| :-----: | :---------------- | :-------------------------------------------------------------------------------------------- |
|  [01]   | `NetAddress`      | IPv4 and IPv6 parsing, canonicalization, and scope checks (replaces `netmask`)                |
|  [02]   | `IpNetwork`       | CIDR subnet containment, prefix math, and overlap checks                                      |
|  [03]   | `IpInterface`     | Host IP paired with network prefix length                                                     |
|  [04]   | `Host`            | Domain name, IP literal, and `host:port` parsing                                              |
|  [05]   | `Dns`             | DNS record query service (`A`, `AAAA`, `TXT`, `MX`, `SRV`, `CNAME`; implemented by `NodeDns`) |
|  [06]   | `AddressResolver` | Hostname-to-address lookup service (implemented by `NodeAddressResolver`)                     |

`ipaddr.js` `range()` names the IANA special-purpose registry rows `NetAddress` scope checks omit (documentation, benchmarking, CGNAT, 6to4, AS112)
