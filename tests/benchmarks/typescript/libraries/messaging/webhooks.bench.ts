import { layer } from '@effect/platform-node/NodeCrypto';
import { Workload } from '@rasm/bench/workload';
import { Endpoint } from '@rasm/webhooks/endpoint';
import { Receiver } from '@rasm/webhooks/receiver';
import { Scheme } from '@rasm/webhooks/signing/scheme';
import { Array, Duration, Effect, Layer, Redacted, Record, Schema } from 'effect';
import { HttpClientRequest, HttpServerRequest } from 'effect/http';
import { assert, describe, it } from 'vitest';

// --- [TYPES] ---------------------------------------------------------------------------

const Delivery = Schema.Struct({ warehouse: Schema.String, items: Schema.Array(Schema.Struct({ sku: Schema.String, quantity: Schema.Int })) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const encodeDelivery = Schema.encodeSync(Schema.fromJsonString(Delivery));

// --- [FIXTURES] ------------------------------------------------------------------------

const KEYS = { hmac: Effect.map(Scheme.generateSecret(), (secret) => ({ signing: secret, verifying: secret })), ed25519: Effect.map(Scheme.generateKeyPair(), ({ privateKey, publicKey }) => ({ signing: privateKey, verifying: Redacted.make(publicKey) })) };

// --- [BENCHMARKS] ----------------------------------------------------------------------

describe('@rasm/webhooks', () => {
    it.for(Record.toEntries(KEYS))('%s signed deliveries', ([algorithm, keys], { bench, random }) =>
        Effect.gen(function* () {
            const context = yield* Layer.build(layer);
            const run = Effect.runPromiseWith(context);
            const { receiver, inputs } = yield* Effect.gen(function* () {
                const { signing, verifying } = yield* keys;
                const key = yield* Effect.filterOrFail(Scheme.standard.loadKey(signing), (loaded) => loaded._tag === 'Signing');
                return {
                    receiver: yield* Receiver.make({ endpoint: Endpoint.make({ protocol: Scheme.standard, payload: Delivery, tolerance: Duration.hours(1) }), secrets: [verifying] }),
                    inputs: yield* Effect.forEach([100, 10_000], (count) =>
                        Effect.gen(function* () {
                            const draw = random.fork(`${algorithm} delivery ${count}`);
                            const event = { warehouse: 'central', items: Array.makeBy(count, (index) => ({ sku: `sku-${index}`, quantity: draw.int(0, 500) })) };
                            const id = `msg_${draw.uuid()}`;
                            const request = HttpClientRequest.post('https://hooks.example.com/inventory').pipe(HttpClientRequest.bodyText(encodeDelivery(event), 'application/json'));
                            return [count, { delivery: { id, event }, incoming: HttpServerRequest.fromClientRequest(yield* Scheme.standard.sign([key], request, { nonce: id })) }] as const;
                        }),
                    ),
                };
            }).pipe(Effect.provide(context));
            yield* Effect.promise(() => Workload.measure(bench, inputs, (workload) => [workload('receiver.verify items', { work: ({ incoming }) => run(receiver.verify(incoming)), verify: ({ id, event }, { delivery }) => assert.deepStrictEqual({ id, event }, delivery), digest: ({ id, event }) => [id, event] })]));
        }).pipe(Effect.scoped, Effect.runPromise),
    );
});
