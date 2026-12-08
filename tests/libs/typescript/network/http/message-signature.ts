import { assert, it } from '@effect/vitest';
import { MessageSignature } from '@rasm/http/message/signature';
import { Duration, Effect, Equal, Function, type Layer, Option } from 'effect';
import { type Digest, Mac, type SecureRandom, Signature } from 'effect/crypto';
import { Headers, HttpClientRequest, HttpServerRequest } from 'effect/http';
import { TestClock } from 'effect/testing';

// --- [CONSTANTS] -----------------------------------------------------------------------

const encoder = new TextEncoder();
const tolerance = Duration.minutes(5);

// --- [OPERATIONS] ----------------------------------------------------------------------

const outcome = (signature: MessageSignature, key: Parameters<MessageSignature['verify']>[0][0], signed: HttpClientRequest.HttpClientRequest) =>
    signature.verify([key], HttpServerRequest.fromClientRequest(signed), tolerance).pipe(Effect.unwrapReason('HttpSecurityError'), Effect.match({ onSuccess: Function.constant('verified'), onFailure: ({ _tag }) => _tag }));

// --- [COMPOSITION] ---------------------------------------------------------------------

const messageSignatures = (crypto: Layer.Layer<Mac.Mac | Signature.Signature | Digest.Digest | SecureRandom.SecureRandom>) => {
    it.effect(
        'signs and verifies RFC 9421 requests across ed25519, ecdsa-p256, rsa-v1_5-sha256, and hmac-sha256 with Content-Digest and staleness checks',
        Effect.fnUntraced(function* () {
            yield* Duration.seconds(1_614_265_330).pipe(Duration.toMillis, TestClock.setTime);
            const signer = yield* Signature.Signature;
            const [edPair, ecPair, rsaPair] = yield* Effect.all([signer.generateKeyPair(Signature.ed25519), signer.generateKeyPair(Signature.ecdsaP256), signer.generateKeyPair(Signature.rsaPkcs1v15Sha256)]);
            const ed = MessageSignature.make({ algorithm: 'ed25519' });
            const ec = MessageSignature.make({ algorithm: 'ecdsa-p256-sha256' });
            const rsa = MessageSignature.make({ algorithm: 'rsa-v1_5-sha256' });
            const hmac = MessageSignature.make({ algorithm: 'hmac-sha256' });
            const [edSigning, edVerifying, ecSigning, ecVerifying, rsaSigning, rsaVerifying, hmacKey] = yield* Effect.all([
                ed.loadKey({ keyid: 'ed-1', key: edPair.privateKey }),
                ed.loadKey({ keyid: 'ed-1', key: edPair.publicKey }),
                ec.loadKey({ keyid: 'ec-1', key: ecPair.privateKey }),
                ec.loadKey({ keyid: 'ec-1', key: ecPair.publicKey }),
                rsa.loadKey({ keyid: 'rsa-1', key: rsaPair.privateKey }),
                rsa.loadKey({ keyid: 'rsa-1', key: rsaPair.publicKey }),
                Effect.flatMap(Mac.key(Mac.hmacSha256, encoder.encode('rfc9421-shared-secret')), (key) => hmac.loadKey({ keyid: 'hm-1', key })),
            ]);
            const request = HttpClientRequest.post('https://hooks.example.com/rfc9421').pipe(HttpClientRequest.bodyUint8Array(encoder.encode('{"test": 2432232314}'), 'application/json'));
            const [edSigned, ecSigned, rsaSigned, hmacSigned] = yield* Effect.all([ed.sign([edSigning], request), ec.sign([ecSigning], request), rsa.sign([rsaSigning], request), hmac.sign([hmacKey], request)]);
            const results = yield* Effect.all([
                outcome(ed, edVerifying, edSigned),
                outcome(ec, ecVerifying, ecSigned),
                outcome(rsa, rsaVerifying, rsaSigned),
                outcome(hmac, hmacKey, hmacSigned),
                outcome(ed, edVerifying, edSigned.pipe(HttpClientRequest.bodyUint8Array(encoder.encode('{"tampered":true}'), 'application/json'))),
                outcome(ed, edVerifying, edSigned.pipe(HttpClientRequest.setUrl('https://other.example.com/rfc9421'))),
                outcome(ed, edVerifying, edSigned.pipe(HttpClientRequest.removeHeader('signature'))),
            ]);
            yield* TestClock.adjust('6 minutes');
            const stale = yield* outcome(ed, edVerifying, edSigned);
            assert.deepStrictEqual([...results, stale], ['verified', 'verified', 'verified', 'verified', 'Mismatch', 'Mismatch', 'Unsigned', 'Stale']);
            assert.strictEqual(Option.isSome(Headers.get(edSigned.headers, 'content-digest')), true);
            assert.strictEqual(Option.isSome(Headers.get(edSigned.headers, 'signature-input')), true);
            assert.strictEqual(Equal.equals(MessageSignature.make({ algorithm: 'ed25519' }), ed), true);
        }, Effect.provide(crypto)),
    );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { messageSignatures };
