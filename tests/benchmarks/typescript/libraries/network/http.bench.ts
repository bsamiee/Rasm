import { layer } from '@effect/platform-node/NodeCrypto';
import { EventSource } from '@rasm/http/event-source';
import { MessageSignature } from '@rasm/http/message/signature';
import { BenchmarkCase } from '@rasm/testing/bench/case';
import { Oracle } from '@rasm/testing/bench/oracle';
import { Array, Duration, Effect, type Layer, Option, Record, Stream } from 'effect';
import { Mac, Signature } from 'effect/crypto';
import { Sse } from 'effect/encoding';
import { Headers, HttpClientRequest, HttpServerRequest } from 'effect/http';
import { assert, describe, it } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const BODY_SIZES = Array.make(1024, 1024 * 1024);
const EVENT_COUNTS = Array.make(1000, 100_000);
const CHUNK = 1400;
const TOLERANCE = Duration.hours(1);
const COMPONENTS = ['@method', '@target-uri', 'content-type'];
const encoder = new TextEncoder();
const SCHEMES = {
    ed25519: (scheme: MessageSignature) =>
        Effect.flatMap(
            Signature.Signature.use((signer) => signer.generateKeyPair(Signature.ed25519)),
            ({ privateKey, publicKey }) => Effect.all({ signing: scheme.loadKey({ keyid: 'deploy', key: privateKey }), verifying: scheme.loadKey({ keyid: 'deploy', key: publicKey }) }),
        ),
    'hmac-sha256': (scheme: MessageSignature) =>
        Mac.key(Mac.hmacSha256, encoder.encode('rfc9421-shared-secret-of-the-deploy-hook')).pipe(
            Effect.flatMap((key) => scheme.loadKey({ keyid: 'deploy', key })),
            Effect.map((key) => ({ signing: key, verifying: key })),
        ),
} as const;

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/http', () => {
    it.for(Record.toEntries(SCHEMES))('%s RFC 9421 signature with content digest', ([algorithm, keys], { bench, random }) =>
        Effect.gen(function* () {
            const run = Effect.runPromiseWith(yield* Effect.context<Layer.Success<typeof layer>>());
            const scheme = MessageSignature.make({ algorithm, label: 'sig1', components: COMPONENTS });
            const { signing, verifying } = yield* keys(scheme);
            const rows = yield* Effect.forEach(BODY_SIZES, (size) =>
                Effect.gen(function* () {
                    const request = HttpClientRequest.post('https://api.example.com/v1/artifacts').pipe(HttpClientRequest.bodyUint8Array(random.fork(`body-${size}`).bytes(size), 'application/octet-stream'));
                    const incoming = HttpServerRequest.fromClientRequest(yield* scheme.sign([signing], request));
                    return [
                        BenchmarkCase.async(bench, `messageSignature.sign ${size / 1024} KiB body`, {
                            work: () => run(scheme.sign([signing], request)),
                            validate: (signed) => {
                                assert.isTrue(Option.isSome(Headers.get(signed.headers, 'signature')));
                                assert.include(
                                    Option.getOrElse(Headers.get(signed.headers, 'signature-input'), () => ''),
                                    '"content-digest"',
                                );
                            },
                            fingerprint: (signed) => Option.getOrUndefined(Headers.get(signed.headers, 'content-digest')),
                        }),
                        BenchmarkCase.async(bench, `messageSignature.verify ${size / 1024} KiB body`, {
                            work: () => run(scheme.verify([verifying], incoming, TOLERANCE)),
                            validate: ({ label, components }) => {
                                assert.strictEqual(label, 'sig1');
                                assert.includeMembers(
                                    components.map(({ name }) => name),
                                    [...COMPONENTS, 'content-digest'],
                                );
                            },
                            fingerprint: ({ label, components }) => [label, components],
                        }),
                    ];
                }),
            );
            yield* Effect.promise(() => Oracle.scale(bench, rows));
        }).pipe(Effect.provide(layer), Effect.scoped, Effect.runPromise),
    );

    it('SSE chunk splitting across event boundaries', async ({ bench, random }) => {
        const rows = Array.map(EVENT_COUNTS, (count) => {
            const source = random.fork(`events-${count}`);
            const text = Array.makeBy(count, (index) => `id: ${index}\nevent: build.progress\ndata: {"step":${index},"artifact":"component-${source.int(0, 999)}","percent":${source.int(0, 100)}}\n\n`).join('');
            const chunks = Array.makeBy(Math.ceil(text.length / CHUNK), (index) => text.slice(index * CHUNK, (index + 1) * CHUNK));
            return [
                BenchmarkCase.sync(bench, `eventSource.parse ${count} events`, {
                    work: () => Effect.runSync(EventSource.parse(Stream.fromIterable(chunks)).pipe(Stream.runCollect)),
                    validate: (events) =>
                        assert.deepStrictEqual(
                            events.flatMap((event) => (Sse.Retry.is(event) ? [] : [event.id])),
                            Array.makeBy(count, String),
                        ),
                }),
            ];
        });
        await Oracle.scale(bench, rows);
    });
});
