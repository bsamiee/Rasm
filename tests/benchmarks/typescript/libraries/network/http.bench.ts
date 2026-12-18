import { Buffer } from 'node:buffer';
import { createHmac, generateKeyPairSync, hash, verify } from 'node:crypto';
import { layer } from '@effect/platform-node/NodeCrypto';
import { Workload } from '@rasm/bench/workload';
import { EventSource } from '@rasm/http/event-source';
import { MessageSignature } from '@rasm/http/message/signature';
import { Array, ByteSize, Duration, Effect, identity, Layer, Option, Redacted, Stream } from 'effect';
import { Sse } from 'effect/encoding';
import { Headers, HttpClientRequest, HttpServerRequest } from 'effect/http';
import { assert, describe, it } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SECRET = 'rfc9421-shared-secret-of-the-deploy-hook';
const PAIR = generateKeyPairSync('ed25519', { publicKeyEncoding: { type: 'spki', format: 'pem' }, privateKeyEncoding: { type: 'pkcs8', format: 'pem' } });
const ALGORITHMS = [
    { algorithm: 'hmac-sha256', signing: SECRET, verifying: SECRET, holds: (base: string, signature: string) => createHmac('sha256', SECRET).update(base).digest('base64') === signature },
    { algorithm: 'ed25519', signing: PAIR.privateKey, verifying: PAIR.publicKey, holds: (base: string, signature: string) => verify(undefined, Buffer.from(base), PAIR.publicKey, Buffer.from(signature, 'base64')) },
] as const;
const TARGET = 'https://api.example.com/v1/artifacts';
const CHUNK = 1400;

// --- [OPERATIONS] ----------------------------------------------------------------------

const post = (body: Uint8Array) => HttpClientRequest.post(TARGET).pipe(HttpClientRequest.bodyUint8Array(body, 'application/octet-stream'));
const header = (message: HttpClientRequest.HttpClientRequest, name: string) => Option.getOrThrow(Headers.get(message.headers, name));

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/http', () => {
    it.for(ALGORITHMS)('$algorithm signatures over 1 KiB requests', ({ algorithm, signing, verifying, holds }, { bench, random }) =>
        Effect.gen(function* () {
            const context = yield* Layer.build(layer);
            const run = Effect.runPromiseWith(context);
            const scheme = MessageSignature.make({ algorithm });
            const [signer, verifier] = yield* Effect.all([Effect.filterOrFail(scheme.loadKey(Redacted.make(signing)), (key) => key._tag === 'Signing'), scheme.loadKey(Redacted.make(verifying))]).pipe(Effect.provide(context));
            const inputs = yield* Effect.forEach([10, 100], (count) => {
                const draw = random.fork(`${algorithm} requests ${count}`);
                const bodies = Array.makeBy(count, () => draw.bytes(1024));
                const requests = bodies.map(post);
                return Effect.map(
                    Effect.forEach(requests, (request) => scheme.sign([signer], request)),
                    (signed) => [count, { requests, digests: bodies.map((body) => `sha-256=:${hash('sha256', body, 'base64')}:`), incoming: signed.map((request) => HttpServerRequest.fromClientRequest(request)) }] as const,
                );
            });
            yield* Effect.promise(() =>
                Workload.measure(bench, inputs, (workload) => [
                    workload('messageSignature.sign requests', {
                        work: ({ requests }) => run(Effect.forEach(requests, (request) => scheme.sign([signer], request))),
                        verify: (signed, { digests }) => {
                            assert.deepStrictEqual(
                                signed.map((request) => header(request, 'content-digest')),
                                digests,
                            );
                            assert.isTrue(
                                signed.every((request) => {
                                    const base = ['"@method": POST', `"@target-uri": ${TARGET}`, `"content-digest": ${header(request, 'content-digest')}`, `"@signature-params": ${header(request, 'signature-input').slice('sig1='.length)}`].join('\n');
                                    return holds(base, header(request, 'signature').slice('sig1=:'.length, -1));
                                }),
                            );
                        },
                        digest: (signed) => signed.map((request) => header(request, 'content-digest')),
                        cost: identity,
                    }),
                    workload('messageSignature.verify requests', {
                        work: ({ incoming }) => run(Effect.forEach(incoming, (request) => scheme.verify([verifier], request, Duration.hours(1)))),
                        verify: (verified, { incoming }) =>
                            assert.deepStrictEqual(
                                verified.map(({ components }) => components.map(({ name }) => name)),
                                incoming.map(() => ['@method', '@target-uri', 'content-digest']),
                            ),
                        digest: (verified) => verified.map(({ components }) => components),
                        cost: identity,
                    }),
                ]),
            );
        }).pipe(Effect.scoped, Effect.runPromise),
    );

    it('content digest of large bodies', ({ bench, random }) =>
        Effect.gen(function* () {
            const context = yield* Layer.build(layer);
            const run = Effect.runPromiseWith(context);
            const scheme = MessageSignature.make({ algorithm: 'hmac-sha256' });
            const key = yield* Effect.filterOrFail(scheme.loadKey(Redacted.make(SECRET)), (loaded) => loaded._tag === 'Signing').pipe(Effect.provide(context));
            const inputs = [4, 64].map((size) => {
                const body = random.fork(`body ${size}`).bytes(ByteSize.toNumberUnsafe(ByteSize.mebibytes(size)));
                return [size, { request: post(body), digest: `sha-256=:${hash('sha256', body, 'base64')}:` }] as const;
            });
            yield* Effect.promise(() =>
                Workload.measure(bench, inputs, (workload) => [
                    workload('messageSignature.sign MiB', { work: ({ request }) => run(scheme.sign([key], request)), verify: (signed, { digest }) => assert.strictEqual(header(signed, 'content-digest'), digest), digest: (signed) => header(signed, 'content-digest'), cost: identity }),
                ]),
            );
        }).pipe(Effect.scoped, Effect.runPromise));

    it('server-sent events split across chunks', async ({ bench, random }) => {
        await Workload.measure(
            bench,
            [1000, 10_000].map((count) => {
                const draw = random.fork(`events ${count}`);
                const events = Array.makeBy(count, (index) => ({ id: String(index), event: 'build.progress', data: `Step ${index} compiled component-${draw.int(0, 999)} at ${draw.int(0, 100)} percent` }));
                const text = events.map(({ id, event, data }) => `id: ${id}\nevent: ${event}\ndata: ${data}\n\n`).join('');
                return [count, { events, chunks: Array.makeBy(Math.ceil(text.length / CHUNK), (index) => text.slice(index * CHUNK, (index + 1) * CHUNK)) }] as const;
            }),
            (workload) => [
                workload('EventSource.parse events', {
                    work: ({ chunks }) => Effect.runSync(EventSource.parse(Stream.fromIterable(chunks)).pipe(Stream.runCollect)),
                    verify: (parsed, { events }) =>
                        assert.deepStrictEqual<unknown>(
                            parsed.map((item) => (Sse.Retry.is(item) ? item : { id: item.id, event: item.event, data: item.data })),
                            events,
                        ),
                    cost: identity,
                }),
            ],
        );
    });
});
