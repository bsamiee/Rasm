import { layer as crypto } from '@effect/platform-node/NodeCrypto';
import { assert, it } from '@effect/vitest';
import { Scheme } from '@rasm/webhooks/scheme';
import { TailscaleEvent } from '@rasm/webhooks/tailscale';
import { Duration, Effect, Equal, Function, Layer, Option, Record, Redacted, Result } from 'effect';
import { Digest, Mac, SecureRandom } from 'effect/crypto';
import { Base64 } from 'effect/encoding';
import { Headers } from 'effect/http';
import { TestClock } from 'effect/testing';
import { makeWebhook, outcome, pair, tolerance, vectors } from '#/fixtures';

// --- [CONSTANTS] -----------------------------------------------------------------------

const second = Duration.toMillis('1 second');
const clocks = { early: -Duration.toMillis(tolerance) - second, soon: -Duration.toMillis(tolerance), edge: Duration.toMillis(tolerance), late: Duration.toMillis(tolerance) + second };

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect.each(['standard', 'binary', 'tailscale', 'github'] as const)(
    'accepts the timestamp of scheme row %s at the tolerance in either direction and refuses one a second past it',
    Effect.fnUntraced(function* (row) {
        const { scheme, secret, id, at, bytes, accepted, late } = vectors[row];
        const webhook = yield* makeWebhook(scheme, secret);
        const signedAt = Duration.toMillis(Duration.seconds(at));
        const headers = yield* Effect.andThen(TestClock.setTime(signedAt), webhook.sign(id, bytes));
        const results = yield* Effect.all(Record.map(clocks, (offset) => Effect.andThen(TestClock.setTime(signedAt + offset), outcome(webhook.verify(headers, bytes)))));
        assert.deepStrictEqual(results, { early: late, soon: accepted, edge: accepted, late });
    }, Effect.provide(crypto)),
);
it.effect.each([Scheme.standard, Scheme.stripe])(
    'accepts either secret of a sender signing with two in the $signatureHeader header syntax',
    Effect.fnUntraced(function* (scheme) {
        const { id, bytes, secret, foreign } = vectors.standard;
        const [both, former, latter, mixed, stranger] = yield* Effect.all([makeWebhook(scheme, secret, foreign), makeWebhook(scheme, secret), makeWebhook(scheme, foreign), makeWebhook(scheme, vectors.svix.secret, foreign), makeWebhook(scheme, vectors.svix.secret)]);
        const [doubled, single] = yield* Effect.all([both.sign(id, bytes), former.sign(id, bytes)]);
        const results = yield* Effect.forEach([former.verify(doubled, bytes), latter.verify(doubled, bytes), mixed.verify(doubled, bytes), both.verify(single, bytes), stranger.verify(doubled, bytes), latter.verify(single, bytes)], outcome);
        assert.deepStrictEqual(results, ['verified', 'verified', 'verified', 'verified', 'Mismatch', 'Mismatch']);
    }, Effect.provide(crypto)),
);
it.effect(
    'verifies with a public key that cannot sign',
    Effect.fnUntraced(function* () {
        const { id, bytes, secret } = vectors.standard;
        const [signer, verifier, shared] = yield* Effect.all([makeWebhook(Scheme.standard, pair.private), makeWebhook(Scheme.standard, pair.public), makeWebhook(Scheme.standard, secret)]);
        const signed = yield* signer.sign(id, bytes);
        assert.deepStrictEqual(yield* Effect.all([outcome(verifier.verify(signed, bytes)), Effect.match(verifier.sign(id, bytes), { onSuccess: Function.constant('signed'), onFailure: ({ _tag }) => _tag }), outcome(shared.verify(signed, bytes))]), ['verified', 'IllegalArgumentError', 'Mismatch']);
    }, Effect.provide(crypto)),
);
it.effect(
    'keys a delivery by the id its signature covers, and by the SHA-256 of its body where the signature covers none',
    Effect.fnUntraced(function* () {
        const { id, bytes, secret } = vectors.standard;
        const bodyDigest = 'ae858931f67887e8150d6f96c9fe03062c1df36b4464c4ddc8e002c084d5d198';
        const verifyDeliveryIds = Effect.fnUntraced(function* (scheme: Scheme, change: (headers: Headers.Headers) => Headers.Headers) {
            const webhook = yield* makeWebhook(scheme, secret);
            const [initial, repeated] = yield* Effect.all([webhook.sign(id, bytes), Effect.andThen(TestClock.adjust('1 minute'), webhook.sign(id, bytes))]);
            return yield* Effect.forEach([initial, repeated, change(initial)], (headers) => webhook.verify(headers, bytes).pipe(Effect.unwrapReason('WebhookError'), Effect.match({ onSuccess: (delivery) => delivery.id, onFailure: ({ _tag }) => _tag })));
        });
        const keys = yield* Effect.all([verifyDeliveryIds(Scheme.standard, Headers.set('webhook-id', 'replayed')), verifyDeliveryIds(Scheme.github, Headers.set('x-github-delivery', 'replayed')), verifyDeliveryIds(Scheme.tailscale, Function.identity)]);
        assert.deepStrictEqual(keys, [
            [id, id, 'Mismatch'],
            [bodyDigest, bodyDigest, bodyDigest],
            [bodyDigest, bodyDigest, bodyDigest],
        ]);
    }, Effect.provide(crypto)),
);
it.effect(
    'parses Base64 padding inside an equals-separated scheme, keeps Scheme.keyed equal by value, and excludes timestamp entries from parsed signatures',
    Effect.fnUntraced(function* () {
        const padded = new Scheme({ ...Scheme.tailscale, encoding: Base64 });
        const { id, bytes, secret } = vectors.tailscale;
        const webhook = yield* makeWebhook(padded, secret);
        const headers = yield* webhook.sign(id, bytes);
        const parsed = Result.getOrThrow(Scheme.tailscale.parse(Headers.fromInput({ [Scheme.tailscale.signatureHeader]: vectors.tailscale.signed }), bytes));
        assert.strictEqual(Equal.equals(Scheme.keyed('x-sig', 'v1', { timestamp: 't' }), Scheme.keyed('x-sig', 'v1', { timestamp: 't' })), true);
        assert.deepStrictEqual(
            parsed.signatures.map(({ label }) => label),
            ['v1'],
        );
        assert.strictEqual(Option.getOrUndefined(Headers.get(headers, padded.signatureHeader))?.endsWith('='), true);
        assert.strictEqual(yield* outcome(webhook.verify(headers, bytes)), 'verified');
    }, Effect.provide(crypto)),
);
it.effect(
    'builds and verifies a Tailscale webhook with Mac and Digest services alone',
    Effect.fnUntraced(
        function* () {
            const { secret, at, bytes, signed } = vectors.tailscale;
            const webhook = yield* TailscaleEvent.webhook([Redacted.make(secret)]);
            yield* Duration.seconds(at).pipe(Duration.toMillis, TestClock.setTime);
            const delivery = yield* webhook.verify(Headers.fromInput({ [Scheme.tailscale.signatureHeader]: signed }), bytes);
            assert.strictEqual(delivery.event.length, 1);
        },
        Effect.provide(Layer.merge(Mac.layerWebCrypto, Digest.layerWebCrypto).pipe(Layer.provide(SecureRandom.layerWebCrypto))),
    ),
);
