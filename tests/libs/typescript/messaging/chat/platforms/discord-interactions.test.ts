import { DiscordChat } from '@effect/chat-discord';
import { assert, it } from '@effect/vitest';
import { DiscordInteractions } from '@rasm/chat/platforms/discord-interactions';
import { Discord } from '@rasm/webhooks/providers/discord';
import { DiscordConfig, DiscordRESTMemoryLive } from 'dfx';
import { Array, Clock, Config, Context, Effect, Layer, Redacted, Ref, Schema } from 'effect';
import { Chat, ChatInteraction } from 'effect/chat';
import { Digest, SecureRandom, Signature } from 'effect/crypto';
import { HttpClient, HttpClientRequest, HttpClientResponse, HttpRouter } from 'effect/http';

// --- [FIXTURES] ------------------------------------------------------------------------

const crypto = Layer.mergeAll(Digest.layerWebCrypto, Signature.layerWebCrypto).pipe(Layer.provideMerge(SecureRandom.layerWebCrypto));
const review = ChatInteraction.command('review', { description: 'Review a document', argument: { name: 'title', description: 'Document title' } });
const handlers = ChatInteraction.group(review)
    .toLayer({ review: ({ text }) => Effect.succeed(ChatInteraction.respond({ markdown: text, visibility: 'public' })) })
    .pipe(Layer.provideMerge(ChatInteraction.layer()));

const openBot = Effect.gen(function* () {
    const generate = Signature.Signature.use((signer) => signer.generateKeyPair(Signature.ed25519));
    const [keys, stranger] = yield* Effect.all([generate, generate]);
    const callbacks = yield* Ref.make(Array.empty<readonly [string, unknown]>());
    const rest = HttpClient.make((request) =>
        HttpClientRequest.toWeb(request).pipe(
            Effect.flatMap((web) => Effect.promise(() => web.json())),
            Effect.orDie,
            Effect.flatMap((body) => Ref.update(callbacks, Array.append([new URL(request.url).pathname, body] as const))),
            Effect.as(HttpClientResponse.fromWeb(request, new Response(null, { status: 204 }))),
        ),
    );
    const discord = DiscordChat.layer.pipe(Layer.provide(DiscordRESTMemoryLive), Layer.provide(DiscordConfig.layer({ token: Redacted.make('bot') })), Layer.provide(Layer.succeed(HttpClient.HttpClient, rest)), Layer.provide(Chat.layer));
    const routes = DiscordInteractions.layerConfig(Config.succeed({ path: '/discord', publicKey: keys.publicKey })).pipe(Layer.provideMerge(Layer.mergeAll(crypto, discord, handlers)));
    const { handler } = yield* Effect.acquireRelease(
        Effect.sync(() => HttpRouter.toWebHandler(routes, { disableLogger: true })),
        ({ dispose }) => Effect.promise(dispose),
    );
    const clock = Context.make(Clock.Clock, yield* Clock.Clock);
    const send = Effect.fnUntraced(function* (payload: unknown, { privateKey }: { readonly privateKey: Signature.PrivateKey<Signature.Ed25519> } = keys) {
        const { sign } = yield* Discord.scheme.loadSigner([privateKey]);
        const signed = yield* HttpClientRequest.post('https://bot.example/discord').pipe(HttpClientRequest.bodyJsonUnsafe(payload), (request) => sign(request, { nonce: 'interaction' }), Effect.flatMap(HttpClientRequest.toWeb));
        return yield* Effect.promise(async () => {
            const response = await handler(signed, clock);
            return [response.status, await response.text()] as const;
        });
    });
    return { send, stranger, callbacks };
});

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'answers a PING of Discord and refuses one signed by another',
    Effect.fnUntraced(function* () {
        const { send, stranger } = yield* openBot;
        assert.deepStrictEqual(yield* send({ type: 1 }), [200, '{"type":1}']);
        assert.strictEqual((yield* send({ type: 1 }, stranger))[0], 401);
        assert.strictEqual((yield* send({ type: 'invalid' }))[0], 400);
    }, Effect.provide(crypto)),
);

it.effect(
    'answers each of several commands at once through the callback of its own token',
    Effect.fnUntraced(function* () {
        const { send, callbacks } = yield* openBot;
        const answered = yield* Effect.forEach(['alpha', 'beta'], (title) => send({ id: '200', channel_id: '400', application_id: '300', type: 2, token: `token-${title}`, user: { id: '500' }, data: { type: 1, name: 'review', options: [{ type: 3, name: 'title', value: title }] } }), { concurrency: 'unbounded' });
        assert.deepStrictEqual(answered, [
            [202, ''],
            [202, ''],
        ]);
        const read = Schema.decodeUnknownEffect(Schema.Struct({ type: Schema.Int, data: Schema.Struct({ content: Schema.String }) }));
        assert.sameDeepMembers(
            yield* Effect.forEach(yield* Ref.get(callbacks), ([path, body]) => Effect.map(read(body), ({ type, data }) => [path.slice(path.indexOf('/interactions')), type, data.content])),
            ['alpha', 'beta'].map((title) => [`/interactions/200/token-${title}/callback`, 4, title]),
        );
    }, Effect.provide(crypto)),
);
