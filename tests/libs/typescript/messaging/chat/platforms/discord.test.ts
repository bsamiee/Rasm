import { assert, it } from '@effect/vitest';
import { Discord } from '@rasm/chat/platforms/discord';
import { Endpoint } from '@rasm/webhooks/endpoint';
import { Sender } from '@rasm/webhooks/sender';
import { Scheme } from '@rasm/webhooks/signing/scheme';
import { ShardStateStore } from 'dfx/DiscordGateway/Shard/StateStore';
import { Effect, Layer, Option, Schema } from 'effect';
import { ChatInteraction } from 'effect/chat';
import { Digest, Mac, SecureRandom, Signature } from 'effect/crypto';
import { HttpClientRequest, HttpServerRequest, HttpServerResponse } from 'effect/http';
import { Persistence } from 'effect/persistence';

// --- [CONSTANTS] -----------------------------------------------------------------------

const crypto = Layer.mergeAll(Digest.layerWebCrypto, Mac.layerWebCrypto, Signature.layerWebCrypto).pipe(Layer.provideMerge(SecureRandom.layerWebCrypto));

// --- [OPERATIONS] ----------------------------------------------------------------------

it.effect(
    'authenticates a Discord heartbeat before returning the protocol PONG envelope',
    Effect.fnUntraced(
        function* () {
            const signer = yield* Signature.Signature;
            const pair = yield* signer.generateKeyPair(Signature.ed25519);
            const endpoint = Endpoint.make({ protocol: Scheme.discord, payload: Schema.Struct({ type: Schema.Literal(1) }) });
            const sender = yield* Sender.make({ endpoint, secrets: [pair.privateKey] });
            const handler = yield* Discord.interactionsHandler({ publicKey: pair.publicKey });
            const heartbeat = HttpClientRequest.post('https://bot.example/interactions').pipe(HttpClientRequest.bodyJsonUnsafe({ type: 1 }));
            const unsigned = yield* handler.pipe(Effect.provideService(HttpServerRequest.HttpServerRequest, HttpServerRequest.fromClientRequest(heartbeat)));
            assert.strictEqual(unsigned.status, 401);
            const request = yield* sender.sign(heartbeat, 'heartbeat');
            const response = yield* handler.pipe(Effect.provideService(HttpServerRequest.HttpServerRequest, HttpServerRequest.fromClientRequest(request)));
            assert.strictEqual(response.status, 200);
            assert.deepStrictEqual(yield* Effect.promise(() => HttpServerResponse.toWeb(response).json()), { type: 1 });
        },
        Effect.provide(Layer.merge(crypto, ChatInteraction.layer())),
    ),
);

it.effect(
    'returns independent Discord command replies for concurrently authenticated interactions',
    Effect.fnUntraced(function* () {
        const pair = yield* Signature.Signature.use((signer) => signer.generateKeyPair(Signature.ed25519));
        const endpoint = Endpoint.make({ protocol: Scheme.discord, payload: Schema.Json });
        const sender = yield* Sender.make({ endpoint, secrets: [pair.privateKey] });
        const handler = yield* Discord.interactionsHandler({ publicKey: pair.publicKey });
        const command = ChatInteraction.command('review', { description: 'Review a document', argument: { name: 'title', description: 'Document title' } });
        const routes = ChatInteraction.group(command).toLayer({ review: ({ text }) => Effect.succeed(ChatInteraction.respond({ markdown: text, visibility: 'public' })) });
        const replies = yield* Effect.forEach(
            ['alpha', 'beta'],
            (title, index) =>
                Effect.gen(function* () {
                    const payload = { id: String(200 + index), channel_id: '400', application_id: '300', type: 2, token: `fixture-${title}`, user: { id: '500' }, data: { type: 1, name: 'review', options: [{ type: 3, name: 'title', value: title }] } };
                    const request = yield* sender.sign(HttpClientRequest.post('https://bot.example/interactions').pipe(HttpClientRequest.bodyJsonUnsafe(payload)), title);
                    const response = yield* handler.pipe(Effect.provideService(HttpServerRequest.HttpServerRequest, HttpServerRequest.fromClientRequest(request)));
                    const envelope = yield* Effect.promise(() => HttpServerResponse.toWeb(response).json());
                    return { status: response.status, envelope: yield* Schema.decodeUnknownEffect(Schema.Struct({ type: Schema.Int, data: Schema.Struct({ content: Schema.String }) }))(envelope) };
                }),
            { concurrency: 'unbounded' },
        ).pipe(Effect.provide(routes.pipe(Layer.provideMerge(ChatInteraction.layer()))));
        assert.deepStrictEqual(replies, [
            { status: 200, envelope: { type: 4, data: { content: 'alpha' } } },
            { status: 200, envelope: { type: 4, data: { content: 'beta' } } },
        ]);
    }, Effect.provide(crypto)),
);

it.effect(
    'persists Discord shard resume state separately by shard and shard count, and clears only the selected key',
    Effect.fnUntraced(
        function* () {
            const store = yield* ShardStateStore;
            const first = store.forShard([0, 2]);
            const sibling = store.forShard([1, 2]);
            const resharded = store.forShard([0, 4]);
            const resume = { resumeUrl: 'wss://gateway.discord.gg', sequence: 41, sessionId: 'session-1' };
            const another = { resumeUrl: 'wss://gateway.discord.gg', sequence: null, sessionId: 'session-2' };
            assert.deepStrictEqual(yield* first.get, Option.none());
            yield* first.set(resume);
            yield* sibling.set(another);
            assert.deepStrictEqual(yield* first.get, Option.some(resume));
            assert.deepStrictEqual(yield* sibling.get, Option.some(another));
            assert.deepStrictEqual(yield* resharded.get, Option.none());
            yield* first.clear;
            assert.deepStrictEqual(yield* first.get, Option.none());
            assert.deepStrictEqual(yield* sibling.get, Option.some(another));
        },
        Effect.provide(Discord.layerShardStateStore('shards').pipe(Layer.provide(Persistence.layerBackingMemory))),
    ),
);
