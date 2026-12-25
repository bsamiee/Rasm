import { assert, it } from '@effect/vitest';
import { assertNone, assertSome } from '@effect/vitest/utils';
import { Discord } from '@rasm/chat/platforms/discord';
import { Endpoint } from '@rasm/webhooks/endpoint';
import { Sender } from '@rasm/webhooks/sender';
import { Scheme } from '@rasm/webhooks/signing/scheme';
import { ShardStateStore } from 'dfx/DiscordGateway/Shard/StateStore';
import { DiscordREST } from 'dfx/DiscordREST';
import { make } from 'dfx/types';
import { Array, Clock, Context, Effect, Function, Layer, Ref, Schema } from 'effect';
import { ChatInteraction } from 'effect/chat';
import { Digest, Mac, SecureRandom, Signature } from 'effect/crypto';
import { HttpClient, HttpClientRequest, HttpClientResponse, HttpRouter, HttpServerRequest, HttpServerRespondable, HttpServerResponse } from 'effect/http';
import { Persistence } from 'effect/persistence';

// --- [TYPES] ---------------------------------------------------------------------------

const Json = Schema.fromJsonString(Schema.Json);

// --- [FIXTURES] ------------------------------------------------------------------------

const crypto = Layer.mergeAll(Digest.layerWebCrypto, Mac.layerWebCrypto, Signature.layerWebCrypto).pipe(Layer.provideMerge(SecureRandom.layerWebCrypto));

const signedInteraction = Effect.fnUntraced(function* (privateKey: Signature.PrivateKey<Signature.Ed25519>, payload: unknown) {
    const endpoint = Endpoint.make({ protocol: Scheme.discord, payload: Schema.Unknown });
    const sender = yield* Sender.make({ endpoint, secrets: [privateKey] });
    const raw = HttpClientRequest.post('https://bot.example/interactions').pipe(HttpClientRequest.bodyJsonUnsafe(payload));
    return yield* sender.sign(raw, 'interaction');
});

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'authenticates a Discord heartbeat before returning the protocol PONG envelope',
    Effect.fnUntraced(
        function* () {
            const pair = yield* Signature.Signature.use((signer) => signer.generateKeyPair(Signature.ed25519));
            const handler = yield* Discord.interactionsHandler({ publicKey: pair.publicKey });
            const heartbeat = HttpClientRequest.post('https://bot.example/interactions').pipe(HttpClientRequest.bodyJsonUnsafe({ type: 1 }));
            const unsigned = yield* handler.pipe(Effect.catchTag('HttpSecurityError', HttpServerRespondable.toResponse), Effect.provideService(HttpServerRequest.HttpServerRequest, HttpServerRequest.fromClientRequest(heartbeat)));
            assert.strictEqual(unsigned.status, 401);
            const request = yield* signedInteraction(pair.privateKey, { type: 1 });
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
        const handler = yield* Discord.interactionsHandler({ publicKey: pair.publicKey });
        const command = ChatInteraction.command('review', { description: 'Review a document', argument: { name: 'title', description: 'Document title' } });
        const routes = ChatInteraction.group(command).toLayer({ review: ({ text }) => Effect.succeed(ChatInteraction.respond({ markdown: text, visibility: 'public' })) });
        const replies = yield* Effect.forEach(
            ['alpha', 'beta'],
            (title, index) =>
                Effect.gen(function* () {
                    const payload = { id: String(200 + index), channel_id: '400', application_id: '300', type: 2, token: `token-${title}`, user: { id: '500' }, data: { type: 1, name: 'review', options: [{ type: 3, name: 'title', value: title }] } };
                    const request = yield* signedInteraction(pair.privateKey, payload);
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

it.effect.each([
    { label: 'unrecognized interaction type', payload: { id: '1', type: 4, token: 'tok', application_id: '300' }, status: 200, body: '{"type":6}' },
    { label: 'unhandled button click', payload: { id: '2', type: 3, token: 'tok', application_id: '300', channel_id: '400', user: { id: '500' }, message: { id: '600', channel_id: '400' }, data: { component_type: 2, custom_id: 'missing' } }, status: 200, body: '{"type":6}' },
    { label: 'unhandled slash command', payload: { id: '3', type: 2, token: 'tok', application_id: '300', channel_id: '400', user: { id: '500' }, data: { type: 1, name: 'missing' } }, status: 503, body: '' },
    { label: 'signed malformed payload', payload: { type: 'invalid' }, status: 400, body: '' },
])(
    'answers $label on the interactions webhook with status $status',
    Effect.fnUntraced(function* ({ payload, status, body }) {
        const pair = yield* Signature.Signature.use((signer) => signer.generateKeyPair(Signature.ed25519));
        const routes = Discord.layerInteractionsWebhook({ publicKey: pair.publicKey, path: '/discord/interactions' });
        const served = yield* Effect.acquireRelease(
            Effect.sync(() => HttpRouter.toWebHandler(routes.pipe(Layer.provideMerge(Layer.merge(crypto, ChatInteraction.layer()))), { disableLogger: true })),
            ({ dispose }) => Effect.promise(dispose),
        );
        const request = yield* signedInteraction(pair.privateKey, payload);
        const web = yield* request.pipe(HttpClientRequest.setUrl('https://bot.example/discord/interactions'), HttpClientRequest.toWeb);
        const requestContext = Context.make(Clock.Clock, yield* Clock.Clock);
        const response = yield* Effect.promise(() => served.handler(web, requestContext));
        assert.strictEqual(response.status, status);
        assert.strictEqual(yield* Effect.promise(() => response.text()), body);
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
            assertNone(yield* first.get);
            yield* first.set(resume);
            yield* sibling.set(another);
            assertSome(yield* first.get, resume);
            assertSome(yield* sibling.get, another);
            assertNone(yield* resharded.get);
            yield* first.clear;
            assertNone(yield* first.get);
            assertSome(yield* sibling.get, another);
        },
        Effect.provide(Discord.layerShardStateStore('shards').pipe(Layer.provide(Persistence.layerBackingMemory))),
    ),
);

it.effect(
    'falls back cleanly when shard state backing storage fails or returns malformed data',
    Effect.fnUntraced(function* () {
        const broken = Persistence.BackingPersistence.of({
            make: () =>
                Effect.succeed({
                    get: (key) => (key === 'shard/0/2' ? Effect.succeed({ corrupted: true }) : Effect.fail(new Persistence.PersistenceError({ message: 'read failed' }))),
                    getMany: () => Effect.die('unused getMany'),
                    set: () => Effect.fail(new Persistence.PersistenceError({ message: 'write failed' })),
                    setMany: () => Effect.die('unused setMany'),
                    remove: () => Effect.fail(new Persistence.PersistenceError({ message: 'clear failed' })),
                    clear: Effect.die('unused clear'),
                }),
        });
        const store = yield* ShardStateStore.use(Effect.succeed).pipe(Effect.provide(Discord.layerShardStateStore('shards').pipe(Layer.provide(Layer.succeed(Persistence.BackingPersistence, broken)))));
        assertNone(yield* store.forShard([0, 2]).get);
        assertNone(yield* store.forShard([1, 2]).get);
        assert.isUndefined(yield* store.forShard([1, 2]).set({ resumeUrl: 'wss://gateway.discord.gg', sequence: 1, sessionId: 's' }));
        assert.isUndefined(yield* store.forShard([1, 2]).clear);
    }),
);

it.effect(
    'syncs application commands for the authenticated Discord application id',
    Effect.fnUntraced(function* () {
        const requests = yield* Ref.make<readonly { readonly method: string; readonly url: string; readonly body: unknown }[]>([]);
        const http = HttpClient.make((request) =>
            Effect.gen(function* () {
                const raw = request.body._tag === 'Uint8Array' ? new TextDecoder().decode(request.body.body) : undefined;
                const body = raw === undefined ? undefined : yield* Schema.decodeEffect(Json)(raw).pipe(Effect.orDie);
                yield* Ref.update(requests, Array.append({ method: request.method, url: request.url, body }));
                return HttpClientResponse.fromWeb(request, Response.json(request.url.endsWith('/applications/@me') ? { id: 'app-42' } : []));
            }),
        ).pipe(HttpClient.mapRequest(HttpClientRequest.prependUrl('https://discord.com/api/v10')));
        const rest = DiscordREST.of({ ...make(http), withFormData: () => Function.identity, withFiles: () => Function.identity });
        const group = ChatInteraction.group(ChatInteraction.command('review', { description: 'Review a document' }), ChatInteraction.button('ignore', { label: 'Ignore' }));
        yield* Discord.syncCommands(group).pipe(Effect.provideService(DiscordREST, rest));
        assert.deepStrictEqual(yield* Ref.get(requests), [
            { method: 'GET', url: 'https://discord.com/api/v10/applications/@me', body: undefined },
            { method: 'PUT', url: 'https://discord.com/api/v10/applications/app-42/commands', body: [{ name: 'review', description: 'Review a document', type: 1 }] },
        ]);
    }),
);
