import { DiscordChat } from '@effect/chat-discord';
import { assert, it } from '@effect/vitest';
import { DiscordInteractions } from '@rasm/chat/platforms/discord-interactions';
import { Discord } from '@rasm/webhooks/providers/discord';
import { DiscordConfig, DiscordRESTMemoryLive } from 'dfx';
import { Array, Clock, Config, Context, Deferred, Effect, Fiber, Layer, Logger, Redacted, Ref, Schema } from 'effect';
import { Chat, ChatInteraction } from 'effect/chat';
import { Digest, SecureRandom, Signature } from 'effect/crypto';
import { HttpClient, HttpClientRequest, HttpClientResponse, HttpRouter } from 'effect/http';
import { TestClock } from 'effect/testing';

// --- [FIXTURES] ------------------------------------------------------------------------

const crypto = Layer.mergeAll(Digest.layerWebCrypto, Signature.layerWebCrypto).pipe(Layer.provideMerge(SecureRandom.layerWebCrypto));
const review = ChatInteraction.command('review', { description: 'Review a document', argument: { name: 'title', description: 'Document title' } });
const resume = ChatInteraction.button('resume', { label: 'Resume' });
const component = (data: object) => ({ id: '201', type: 3, token: 'token', application_id: '300', channel_id: '400', user: { id: '500' }, message: { id: '600', channel_id: '400' }, data });
const command = (name: string, options: readonly object[] = []) => ({ id: '200', type: 2, token: 'token', application_id: '300', channel_id: '400', user: { id: '500' }, data: { type: 1, name, options } });

const openBot = Effect.gen(function* () {
    const generate = Signature.Signature.use((signer) => signer.generateKeyPair(Signature.ed25519));
    const [keys, stranger] = yield* Effect.all([generate, generate]);
    const callbacks = yield* Ref.make(Array.empty<readonly [string, unknown]>());
    const [handlerStart, hasResumed] = yield* Effect.all([Deferred.make<void>(), Ref.make(false)]);
    const handlers = ChatInteraction.group(review, resume)
        .toLayer({ review: ({ text }) => Effect.succeed(ChatInteraction.respond({ markdown: text, visibility: 'public' })), resume: () => Deferred.succeed(handlerStart, undefined).pipe(Effect.andThen(Effect.sleep('10 seconds')), Effect.andThen(Ref.set(hasResumed, true)), Effect.as(ChatInteraction.ack)) })
        .pipe(Layer.provideMerge(ChatInteraction.layer()));
    const rest = HttpClient.make((request) =>
        HttpClientRequest.toWeb(request).pipe(
            Effect.flatMap((web) => Effect.promise(() => web.json())),
            Effect.orDie,
            Effect.flatMap((body) => Ref.update(callbacks, Array.append([new URL(request.url).pathname, body] as const))),
            Effect.as(HttpClientResponse.fromWeb(request, new Response(null, { status: 204 }))),
        ),
    );
    const discord = DiscordChat.layer.pipe(Layer.provide(DiscordRESTMemoryLive), Layer.provide(DiscordConfig.layer({ token: Redacted.make('bot') })), Layer.provide(Layer.succeed(HttpClient.HttpClient, rest)), Layer.provide(Chat.layer));
    const routes = DiscordInteractions.layerConfig(Config.succeed({ path: '/discord', publicKey: keys.publicKey })).pipe(Layer.provideMerge(Layer.mergeAll(crypto, discord, handlers)), Layer.provideMerge(Logger.layer([])));
    const { handler } = yield* Effect.acquireRelease(
        Effect.sync(() => HttpRouter.toWebHandler(routes, { disableLogger: true })),
        ({ dispose }) => Effect.promise(dispose),
    );
    const clock = Context.make(Clock.Clock, yield* Clock.Clock);
    const send = Effect.fnUntraced(function* (payload: unknown, { privateKey }: { readonly privateKey: Signature.PrivateKey<Signature.Ed25519> } = keys) {
        const { sign } = yield* Discord.scheme.loadSigner([privateKey]);
        const signedRequest = yield* HttpClientRequest.post('https://bot.example/discord').pipe(HttpClientRequest.bodyJsonUnsafe(payload), (request) => sign(request, { nonce: 'interaction' }), Effect.flatMap(HttpClientRequest.toWeb));
        return yield* Effect.promise(async () => {
            const response = await handler(signedRequest, clock);
            return [response.status, await response.text()] as const;
        });
    });
    return { send, stranger, callbacks, handlerStart, hasResumed };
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
        const responses = yield* Effect.forEach(['alpha', 'beta'], (title) => send({ ...command('review', [{ type: 3, name: 'title', value: title }]), token: `token-${title}` }), { concurrency: 'unbounded' });
        assert.deepStrictEqual(responses, [
            [202, ''],
            [202, ''],
        ]);
        const decodeCallback = Schema.decodeUnknownEffect(Schema.Struct({ type: Schema.Int, data: Schema.Struct({ content: Schema.String }) }));
        assert.sameDeepMembers(
            yield* Effect.forEach(yield* Ref.get(callbacks), ([path, body]) => Effect.map(decodeCallback(body), ({ type, data }) => [path.slice(path.indexOf('/interactions')), type, data.content])),
            ['alpha', 'beta'].map((title) => [`/interactions/200/token-${title}/callback`, 4, title]),
        );
    }, Effect.provide(crypto)),
);

it.effect.each([
    { label: 'a click on a menu nothing here reads, so it looks done', payload: component({ component_type: 5, custom_id: 'people', values: ['7'] }), answer: [200, '{"type":6}'], callbacks: [] },
    { label: 'a click nobody handles, so it looks done', payload: component({ component_type: 2, custom_id: 'missing' }), answer: [202, ''], callbacks: [{ type: 6 }] },
    { label: 'nothing to a command of another library', payload: command('missing'), answer: [202, ''], callbacks: [] },
    { label: 'nothing to an autocomplete, which takes no such answer', payload: { ...command('review'), type: 4 }, answer: [202, ''], callbacks: [] },
])(
    'answers $label',
    Effect.fnUntraced(function* ({ payload, answer, callbacks: expected }) {
        const { send, callbacks } = yield* openBot;
        assert.deepStrictEqual<readonly unknown[]>(yield* send(payload), answer);
        assert.deepStrictEqual<readonly unknown[]>(
            (yield* Ref.get(callbacks)).map(([, body]) => body),
            expected,
        );
    }, Effect.provide(crypto)),
);

it.effect(
    'answers a click at the deadline of its handler, which works on to its end',
    Effect.fnUntraced(function* () {
        const { send, callbacks, handlerStart, hasResumed } = yield* openBot;
        const pendingResponse = yield* Effect.forkChild(send(component({ component_type: 2, custom_id: 'resume' })));
        yield* Deferred.await(handlerStart);
        yield* TestClock.adjust('2 seconds');
        assert.deepStrictEqual<readonly unknown[]>(yield* Fiber.join(pendingResponse), [202, '']);
        assert.deepStrictEqual([(yield* Ref.get(callbacks)).map(([, body]) => body), yield* Ref.get(hasResumed)], [[{ type: 6 }], false]);
        yield* TestClock.adjust('8 seconds');
        assert.isTrue(yield* Ref.get(hasResumed));
    }, Effect.provide(crypto)),
);
