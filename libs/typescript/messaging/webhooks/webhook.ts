import { Array, DateTime, Duration, Effect, Option, type Redacted, type Schedule, Schema } from 'effect';
import { Digest } from 'effect/crypto';
import { type Headers, HttpClient, type HttpClientError, HttpClientRequest, type HttpClientResponse, HttpServerRequest, HttpServerResponse } from 'effect/http';
import { PersistedQueue } from 'effect/persistence';
import { WebhookError } from '#/error';
import type { Scheme } from '#/scheme';

// --- [TYPES] ---------------------------------------------------------------------------

interface Delivery<A> {
    readonly id: string;
    readonly event: A;
}
type Webhook<S extends Schema.Top> = Effect.Success<ReturnType<typeof Webhook<S>>>;

// --- [OPERATIONS] ----------------------------------------------------------------------

const [encoder, decoder] = [new TextEncoder(), new TextDecoder()];

const Webhook = Effect.fn('Webhook')(function* <S extends Schema.Top>({ scheme, payload, ...contract }: { readonly scheme: Scheme; readonly payload: S; readonly tolerance: Duration.Input; readonly secrets: Array.NonEmptyReadonlyArray<Redacted.Redacted> }) {
    const [keys, digest] = yield* Effect.all([Effect.forEach(contract.secrets, (secret) => scheme.loadKey(secret)), Digest.Digest]);
    const [tolerance, text] = [Duration.fromInputUnsafe(contract.tolerance), payload.pipe(Schema.toCodecJson, Schema.fromJsonString)];
    const refused = (reason: WebhookError['reason']) => WebhookError.of(reason, scheme.signatureHeader)();
    const verify = Effect.fn('verify')(function* (headers: Headers.Headers, body: Uint8Array) {
        const [{ id, timestamp, content, signatures }, now] = yield* Effect.all([Effect.fromResult(scheme.parse(headers, body)), DateTime.now]);
        yield* Effect.forEach(Array.cartesian(keys, signatures), ([key, { label, bytes }]) => (key.label === label ? key.verify(bytes, content) : Effect.succeed(false))).pipe(Effect.filterOrFail(Array.contains(true), () => refused({ _tag: 'Mismatch' })));
        yield* timestamp.pipe(
            Option.map((signed) => Duration.abs(DateTime.distance(now, signed))),
            Option.filter(Duration.isGreaterThan(tolerance)),
            Option.map((skew) => Effect.fail(refused({ _tag: 'Stale', skew }))),
            Effect.transposeOption,
        );
        return yield* Effect.all({ id: Option.match(id, { onSome: Effect.succeed, onNone: () => digest.digestHex(Digest.sha256, body) }), event: Schema.decodeEffect(text)(decoder.decode(body)) });
    });
    const sign = Effect.fnUntraced(function* (id: string, body: Uint8Array) {
        const timestamp = yield* DateTime.now;
        const content = scheme.signingInput(id, timestamp, body);
        const raw = yield* Effect.forEach(keys, (key) => key.sign(content));
        return scheme.formatHeaders(
            id,
            timestamp,
            Array.zipWith(keys, raw, ({ label }, bytes) => ({ label, bytes })),
        );
    });
    const request = Effect.fnUntraced(function* (url: string | URL, { id, event }: Delivery<S['Type']>) {
        const body = encoder.encode(yield* Schema.encodeEffect(text)(event));
        return HttpClientRequest.post(url, { headers: yield* sign(id, body) }).pipe(HttpClientRequest.bodyUint8Array(body, 'application/json'));
    });
    return {
        scheme,
        payload,
        verify,
        receive: Effect.fnUntraced(function* <E, R>(accept: (delivery: Delivery<S['Type']>) => Effect.Effect<unknown, E, R>) {
            const incoming = yield* HttpServerRequest.HttpServerRequest;
            yield* accept(yield* verify(incoming.headers, new Uint8Array(yield* incoming.arrayBuffer)));
            return HttpServerResponse.empty();
        }),
        sign,
        request,
        deliver: Effect.fnUntraced(function* <B, ES, R>(url: string | URL, delivery: Delivery<S['Type']>, schedule: Schedule.Schedule<B, HttpClientResponse.HttpClientResponse | HttpClientError.HttpClientError, ES, R>) {
            const client = yield* HttpClient.HttpClient;
            return yield* client.pipe(HttpClient.filterStatusOk, HttpClient.retryTransient(schedule)).execute(yield* request(url, delivery));
        }),
        queued: Effect.fnUntraced(function* <E, R>(options: Omit<Parameters<typeof PersistedQueue.make>[0], 'schema'>, work: (delivery: Delivery<S['Type']>, attempts: number) => Effect.Effect<unknown, E, R>) {
            const queue = yield* PersistedQueue.make({ ...options, schema: payload });
            yield* queue.take((event, { id, attempts }) => work({ id, event }, attempts)).pipe(Effect.ignoreCause({ log: 'Warn', message: `${options.name}: webhook queue work failed` }), Effect.forever, Effect.forkScoped);
            return ({ id, event }: Delivery<S['Type']>) => queue.offer(event, { id });
        }),
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { type Delivery, Webhook };
