import { layer } from '@effect/platform-node/NodeCrypto';
import { assert, it } from '@effect/vitest';
import { Endpoint } from '@rasm/webhooks/endpoint';
import { Tailscale } from '@rasm/webhooks/providers/tailscale';
import { Receiver } from '@rasm/webhooks/receiver';
import { Scheme } from '@rasm/webhooks/signing/scheme';
import { Duration, Effect, Equal, Function, Layer, Option, Record, Redacted, Result, Schema, Struct } from 'effect';
import { Digest, Mac, SecureRandom } from 'effect/crypto';
import { Base64 } from 'effect/encoding';
import { Headers, HttpClientRequest, HttpServerRequest } from 'effect/http';
import { TestClock } from 'effect/testing';
import { Fixture } from '#/fixtures';

// --- [CONSTANTS] -----------------------------------------------------------------------

const second = Duration.toMillis('1 second');
const bodyDigest = 'ae858931f67887e8150d6f96c9fe03062c1df36b4464c4ddc8e002c084d5d198';
const clocks = {
    early: -Duration.toMillis(Fixture.tolerance) - second,
    soon: -Duration.toMillis(Fixture.tolerance),
    edge: Duration.toMillis(Fixture.tolerance),
    late: Duration.toMillis(Fixture.tolerance) + second,
};

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect.each(['standard', 'binary', 'tailscale', 'github'] as const)(
    'accepts the timestamp of scheme row %s at the tolerance in either direction and refuses one a second past it',
    Effect.fnUntraced(function* (row) {
        const { scheme, secret, id, at, bytes, accepted, late } = Fixture.vectors[row];
        const { sender, receiver } = yield* Fixture.makePair(scheme, secret);
        const signedAt = Duration.toMillis(Duration.seconds(at));
        const signed = yield* Effect.andThen(TestClock.setTime(signedAt), sender.sign(Fixture.post(bytes), id));
        const results = yield* Effect.all(Record.map(clocks, (offset) => Effect.andThen(TestClock.setTime(signedAt + offset), Fixture.verdict(receiver, signed))));
        assert.deepStrictEqual(results, { early: late, soon: accepted, edge: accepted, late });
    }, Effect.provide(layer)),
);

it.effect.each([Scheme.standard, Scheme.stripe])(
    'accepts either secret of a sender signing with two in the $signatureHeader header syntax',
    Effect.fnUntraced(function* (scheme) {
        const { id, bytes, secret, foreign } = Fixture.vectors.standard;
        const [bothSender, singleSender, bothReceiver, former, latter, mixed, stranger] = yield* Effect.all([
            Fixture.makeSender(scheme, secret, foreign),
            Fixture.makeSender(scheme, secret),
            Fixture.makeReceiver(scheme, secret, foreign),
            Fixture.makeReceiver(scheme, secret),
            Fixture.makeReceiver(scheme, foreign),
            Fixture.makeReceiver(scheme, Fixture.vectors.svix.secret, foreign),
            Fixture.makeReceiver(scheme, Fixture.vectors.svix.secret),
        ]);
        const [doubled, single] = yield* Effect.all([bothSender.sign(Fixture.post(bytes), id), singleSender.sign(Fixture.post(bytes), id)]);
        const results = yield* Effect.all([Fixture.verdict(former, doubled), Fixture.verdict(latter, doubled), Fixture.verdict(mixed, doubled), Fixture.verdict(bothReceiver, single), Fixture.verdict(stranger, doubled), Fixture.verdict(latter, single)]);
        assert.deepStrictEqual(results, ['verified', 'verified', 'verified', 'verified', 'Mismatch', 'Mismatch']);
    }, Effect.provide(layer)),
);

it.effect(
    'verifies with a public key and refuses constructing a Sender with a verify-only public key',
    Effect.fnUntraced(function* () {
        const { id, bytes, secret } = Fixture.vectors.standard;
        const [signer, verifier, shared, refusedSender] = yield* Effect.all([
            Fixture.makeSender(Scheme.standard, Fixture.vectors.ed25519.secret),
            Fixture.makeReceiver(Scheme.standard, Fixture.vectors.ed25519.public),
            Fixture.makeReceiver(Scheme.standard, secret),
            Effect.match(Fixture.makeSender(Scheme.standard, Fixture.vectors.ed25519.public), { onSuccess: Function.constant('built'), onFailure: ({ _tag }) => _tag }),
        ]);
        const signed = yield* signer.sign(Fixture.post(bytes), id);
        const [verified, mismatched] = yield* Effect.all([Fixture.verdict(verifier, signed), Fixture.verdict(shared, signed)]);
        assert.deepStrictEqual([verified, refusedSender, mismatched], ['verified', 'IllegalArgumentError', 'Mismatch']);
    }, Effect.provide(layer)),
);

it.effect.each([
    { label: 'standard', scheme: Scheme.standard, change: HttpClientRequest.setHeader('webhook-id', 'replayed'), expected: [Fixture.vectors.standard.id, Fixture.vectors.standard.id, 'Mismatch'] },
    { label: 'github', scheme: Scheme.github, change: HttpClientRequest.setHeader('x-github-delivery', 'replayed'), expected: [bodyDigest, bodyDigest, bodyDigest] },
    { label: 'tailscale', scheme: Scheme.tailscale, change: Function.identity, expected: [bodyDigest, bodyDigest, bodyDigest] },
])(
    'keys a $label delivery by its signed id or body SHA-256',
    Effect.fnUntraced(function* ({ scheme, change, expected }) {
        const { id, bytes, secret } = Fixture.vectors.standard;
        const { sender, receiver } = yield* Fixture.makePair(scheme, secret);
        const [initial, repeated] = yield* Effect.all([sender.sign(Fixture.post(bytes), id), Effect.andThen(TestClock.adjust('1 minute'), sender.sign(Fixture.post(bytes), id))]);
        const keys = yield* Effect.forEach([initial, repeated, change(initial)], (signed) => receiver.verify(HttpServerRequest.fromClientRequest(signed)).pipe(Effect.unwrapReason('HttpSecurityError'), Effect.match({ onSuccess: Struct.get('id'), onFailure: Struct.get('_tag') })));
        assert.deepStrictEqual(keys, expected);
    }, Effect.provide(layer)),
);

it.effect(
    'preserves structural Equal.equals across Scheme and Endpoint and handles padded Base64 in equals-separated schemes',
    Effect.fnUntraced(function* () {
        const padded = new Scheme({ ...Scheme.tailscale, encoding: Base64 });
        const { id, bytes, secret } = Fixture.vectors.tailscale;
        const { sender, receiver } = yield* Fixture.makePair(padded, secret);
        const signed = yield* sender.sign(Fixture.post(bytes), id);
        const parsed = Result.getOrThrow(Scheme.tailscale.parse(Headers.fromInput({ [Scheme.tailscale.signatureHeader]: Fixture.vectors.tailscale.signed }), bytes));
        assert.strictEqual(Equal.equals(Scheme.keyed('x-sig', 'v1', { timestamp: 't' }), Scheme.keyed('x-sig', 'v1', { timestamp: 't' })), true);
        assert.strictEqual(Equal.equals(Endpoint.make({ protocol: Scheme.standard, payload: Schema.Json }), Endpoint.make({ protocol: Scheme.standard, payload: Schema.Json })), true);
        assert.deepStrictEqual(parsed.signatures.map(Struct.get('label')), ['v1']);
        assert.strictEqual(Option.getOrUndefined(Headers.get(signed.headers, padded.signatureHeader))?.endsWith('='), true);
        assert.strictEqual(yield* Fixture.verdict(receiver, signed), 'verified');
    }, Effect.provide(layer)),
);

it.effect(
    'builds and verifies Tailscale webhooks using only Mac and Digest services',
    Effect.fnUntraced(
        function* () {
            const { secret, at, bytes, signed } = Fixture.vectors.tailscale;
            const receiver = yield* Receiver.make({ endpoint: Tailscale, secrets: [Redacted.make(secret)] });
            yield* Duration.seconds(at).pipe(Duration.toMillis, TestClock.setTime);
            const delivery = yield* receiver.verify(Fixture.post(bytes).pipe(HttpClientRequest.setHeader(Scheme.tailscale.signatureHeader, signed), HttpServerRequest.fromClientRequest));
            assert.strictEqual(delivery.event.length, 1);
            assert.strictEqual(delivery.event[0]?._tag, 'Webhook');
        },
        Effect.provide(Layer.merge(Mac.layerWebCrypto, Digest.layerWebCrypto).pipe(Layer.provide(SecureRandom.layerWebCrypto))),
    ),
);

it.effect(
    'exposes Endpoint jsonSchema, asCodec, eventTypeOf, matchesContentType, and UUIDv7 generateId',
    Effect.fnUntraced(function* () {
        const Item = Schema.Struct({ kind: Schema.Literals(['created', 'deleted']), count: Schema.Int });
        const endpoint = Endpoint.make({ protocol: Scheme.standard, payload: Item, eventType: ({ kind }) => kind, idPrefix: 'evt_' });
        const doc = endpoint.toJsonSchema();
        const bytes = yield* endpoint.encode({ kind: 'created', count: 3 });
        const decoded = yield* Schema.decodeEffect(endpoint.asCodec())(bytes);
        const id = yield* endpoint.generateId();
        const derived = endpoint.with({ idPrefix: 'custom_', tolerance: Duration.minutes(10) });
        const derivedId = yield* derived.generateId();
        assert.strictEqual(doc.dialect, 'draft-2020-12');
        assert.deepStrictEqual(decoded, { kind: 'created', count: 3 });
        assert.deepStrictEqual(endpoint.eventTypeOf(decoded), Option.some('created'));
        assert.strictEqual(endpoint.matchesContentType('application/json; charset=utf-8'), true);
        assert.strictEqual(endpoint.matchesContentType('text/plain'), false);
        assert.strictEqual(id.startsWith('evt_'), true);
        assert.strictEqual(derivedId.startsWith('custom_'), true);
        assert.strictEqual(Duration.equals(derived.tolerance, Duration.minutes(10)), true);
    }, Effect.provide(layer)),
);
