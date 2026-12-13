import { layer } from '@effect/platform-node/NodeCrypto';
import { BenchmarkCase } from '@rasm/testing/bench/case';
import { Oracle } from '@rasm/testing/bench/oracle';
import { Endpoint } from '@rasm/webhooks/endpoint';
import { Receiver } from '@rasm/webhooks/receiver';
import { Scheme } from '@rasm/webhooks/signing/scheme';
import { Array, ByteSize, Cause, Duration, Effect, Layer, Redacted, Record, Schema } from 'effect';
import { HttpClientRequest, HttpServerRequest } from 'effect/http';
import { assert, describe, it } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SIZES = Array.make(1024, 1024 * 1024);
const KEYS = {
    hmac: Effect.map(Scheme.generateSecret(), (secret) => ({ signing: secret, verifying: secret })),
    ed25519: Effect.map(Scheme.generateKeyPair(), ({ privateKey, publicKey }) => ({ signing: privateKey, verifying: Redacted.make(publicKey) })),
};
const encoder = new TextEncoder();

// --- [MODELS] --------------------------------------------------------------------------

const Delivery = Schema.Struct({ type: Schema.String, data: Schema.Struct({ warehouse: Schema.String, items: Schema.Array(Schema.Struct({ sku: Schema.String, quantity: Schema.Int })) }) });
const encodeDelivery = Schema.encodeSync(Schema.fromJsonString(Delivery));

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/webhooks', () => {
    it.for(Record.toEntries(KEYS))('%s signature check and replay window', ([scheme, keys], { bench, random }) =>
        Effect.gen(function* () {
            const context = yield* Layer.build(layer);
            const run = Effect.runPromiseWith(context);
            const { receiver, signing } = yield* Effect.gen(function* () {
                const pair = yield* keys;
                return {
                    receiver: yield* Receiver.make({ endpoint: Endpoint.make({ protocol: Scheme.standard, payload: Delivery, tolerance: Duration.hours(1), maxBodySize: ByteSize.mebibytes(2) }), secrets: [pair.verifying] }),
                    signing: yield* Effect.filterOrFail(
                        Scheme.standard.loadKey(pair.signing),
                        (key) => key._tag === 'Signing',
                        () => new Cause.IllegalArgumentError('Expected a signing key'),
                    ),
                };
            }).pipe(Effect.provide(context));
            const rows = yield* Effect.forEach(SIZES, (size) =>
                Effect.gen(function* () {
                    const source = random.fork(`delivery-${scheme}-${size}`);
                    const items = Array.makeBy(Math.max(1, Math.floor(size / 40)), (index) => ({ sku: `sku-${index.toString().padStart(6, '0')}`, quantity: source.int(0, 500) }));
                    const nonce = `msg_${source.uuid()}`;
                    const request = HttpClientRequest.post('https://hooks.example.com/inventory').pipe(HttpClientRequest.bodyUint8Array(encoder.encode(encodeDelivery({ type: 'inventory.updated', data: { warehouse: 'central', items } })), 'application/json'));
                    const incoming = HttpServerRequest.fromClientRequest(yield* Scheme.standard.sign([signing], request, { nonce }).pipe(Effect.provide(context)));
                    return [
                        BenchmarkCase.async(bench, `receiver.verify ${size / 1024} KiB body`, {
                            work: () => run(receiver.verify(incoming)),
                            validate: ({ id, event }) => {
                                assert.strictEqual(id, nonce);
                                assert.deepStrictEqual(event.data.items, items);
                            },
                            fingerprint: ({ id, event }) => [id, event.data.items.length],
                        }),
                    ];
                }),
            );
            yield* Effect.promise(() => Oracle.scale(bench, rows));
        }).pipe(Effect.scoped, Effect.runPromise),
    );
});
