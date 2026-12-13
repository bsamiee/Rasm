import { SlackChat, SlackWebApi } from '@effect/chat-slack';
import { TeamsChat } from '@effect/chat-teams';
import { TelegramBotApi, TelegramChat } from '@effect/chat-telegram';
import { WhatsAppChat, WhatsAppUpdate } from '@effect/chat-whatsapp';
import { assert, it } from '@effect/vitest';
import { Discord } from '@rasm/chat/platforms/discord';
import { Slack } from '@rasm/chat/platforms/slack';
import { Teams } from '@rasm/chat/platforms/teams';
import { Telegram } from '@rasm/chat/platforms/telegram';
import { WhatsApp } from '@rasm/chat/platforms/whatsapp';
import { Endpoint } from '@rasm/webhooks/endpoint';
import { Sender } from '@rasm/webhooks/sender';
import { Scheme } from '@rasm/webhooks/signing/scheme';
import { ShardStateStore } from 'dfx/DiscordGateway/Shard/StateStore';
import { Array, ConfigProvider, DateTime, Duration, Effect, Layer, Option, Ref, Result, Schema } from 'effect';
import { Chat, ChatError, ChatInteraction, ChatTest } from 'effect/chat';
import { Digest, Mac, SecureRandom, Signature } from 'effect/crypto';
import { HttpClient, HttpClientRequest, HttpClientResponse, HttpServerRequest, HttpServerResponse } from 'effect/http';
import { Persistence } from 'effect/persistence';
import { TestClock } from 'effect/testing';

// --- [CONSTANTS] -----------------------------------------------------------------------

const template = { name: 'order_status', language: 'en_US' };
const stamp = { eventType: 'document_saved', payload: { document: '9' } };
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
                    const payload = {
                        id: String(200 + index),
                        channel_id: '400',
                        application_id: '300',
                        type: 2,
                        token: `fixture-${title}`,
                        user: { id: '500' },
                        data: { type: 1, name: 'review', options: [{ type: 3, name: 'title', value: title }] },
                    };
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

it.effect.each([
    { label: 'success', failure: undefined, landed: false, status: 'posted', searches: [], writes: ['ok'], texts: ['saved document'] },
    { label: 'uncertain and landed', failure: new ChatError.Transport({ retry: 'uncertain' }), landed: true, status: 'recovered', searches: [{ metadata: stamp, after: 'previous' }], writes: ['Transport'], texts: ['saved document'] },
    { label: 'uncertain but no matching post', failure: new ChatError.Transport({ retry: 'uncertain' }), landed: false, status: 'Transport', searches: [{ metadata: stamp, after: 'previous' }], writes: ['Transport'], texts: [] },
    { label: 'certain refusal', failure: new ChatError.Forbidden({ detail: 'denied' }), landed: false, status: 'Forbidden', searches: [], writes: ['Forbidden'], texts: [] },
])(
    'recovers by metadata without duplicate writes after $label',
    Effect.fnUntraced(
        function* ({ failure, landed, status, searches: expectedSearches, writes, texts }) {
            const fake = yield* ChatTest.ChatTest;
            const thread = yield* fake.makeThread();
            const searches = yield* Ref.make<readonly { readonly metadata: SlackChat.SlackMetadata; readonly after: string | undefined }[]>([]);
            const slack = SlackChat.SlackChat.of({
                teamId: 'work',
                botUserId: Effect.die('unused botUserId'),
                botId: Effect.die('unused botId'),
                user: () => Effect.die('unused user'),
                interaction: () => Effect.die('unused interaction'),
                findPosts: (address, metadata, options) => Ref.update(searches, Array.append({ metadata, after: options?.after })).pipe(Effect.andThen(fake.messages(address))),
            });
            yield* Option.fromUndefinedOr(failure).pipe(
                Option.map((reason) => fake.failNext('post', reason, { landed })),
                Effect.transposeOption,
            );
            const result = yield* Slack.postIdempotent(thread, { markdown: 'saved document' }, { metadata: stamp, after: 'previous' }).pipe(Effect.provideService(SlackChat.SlackChat, slack), Effect.result);
            const messages = yield* fake.messages(thread);
            assert.deepStrictEqual(
                messages.map(({ text }) => text),
                texts,
            );
            assert.deepStrictEqual(yield* Ref.get(searches), expectedSearches);
            assert.deepStrictEqual(
                (yield* fake.calls).filter(({ op }) => op === 'post').map(({ outcome }) => outcome),
                writes,
            );
            assert.strictEqual(
                Result.match(result, {
                    onSuccess: ({ posted, recovered }) => {
                        assert.strictEqual(posted.id, messages[0]?.id);
                        assert.deepStrictEqual(posted.thread, thread);
                        return recovered ? 'recovered' : 'posted';
                    },
                    onFailure: (error) => error.reason._tag,
                }),
                status,
            );
        },
        Effect.provide(ChatTest.layer({ platform: 'slack' })),
    ),
);

it.effect(
    'deletes a Slack orphan message and attempts every file even when one cleanup fails',
    Effect.fnUntraced(
        function* () {
            const fake = yield* ChatTest.ChatTest;
            const chat = yield* Chat.Chat;
            const thread = yield* fake.makeThread();
            const orphan = yield* chat.post(thread, { markdown: 'incomplete' });
            const deleted = yield* Ref.make<readonly unknown[]>([]);
            const api = SlackWebApi.SlackWebApi.of({
                call: (method, body, options) => Ref.update(deleted, Array.append({ method, body, options })).pipe(Effect.andThen(body['file'] === 'f2' ? Effect.fail(new ChatError.ChatError({ platform: 'slack', op: method, reason: new ChatError.Forbidden({}) })) : Effect.succeed({ ok: true }))),
            });
            const attachFailure = new SlackChat.SlackAttachFailed({ thread, messageId: orphan.id, fileIds: ['f1', 'f2', 'f3'], reason: new ChatError.Transport({ retry: 'uncertain' }) });
            const reason = new ChatError.Transport({ retry: 'uncertain', cause: attachFailure });
            yield* fake.failNext('post', reason);
            const reports = yield* Ref.make<readonly Effect.Success<ReturnType<typeof Slack.cleanupAttachFailure>>[]>([]);
            const actual = yield* Effect.flip(Slack.postWithOrphanCleanup(thread, { markdown: 'incomplete' }, (report) => Ref.update(reports, Array.append(report))).pipe(Effect.provideService(SlackWebApi.SlackWebApi, api)));
            assert.strictEqual(actual.reason, reason);
            assert.deepStrictEqual(yield* fake.messages(thread), []);
            assert.deepStrictEqual(yield* Ref.get(deleted), [
                { method: 'files.delete', body: { file: 'f1' }, options: { write: true } },
                { method: 'files.delete', body: { file: 'f2' }, options: { write: true } },
                { method: 'files.delete', body: { file: 'f3' }, options: { write: true } },
            ]);
            assert.deepStrictEqual(yield* Ref.get(reports), [{ thread, messageId: orphan.id, messageDeleted: true, deletedFileIds: ['f1', 'f3'], failedFileIds: ['f2'] }]);
        },
        Effect.provide(ChatTest.layer({ platform: 'slack' })),
    ),
);

it.effect(
    'derives Teams Connector and token-service egress from the configured cloud rather than the public cloud',
    Effect.fnUntraced(function* () {
        const requests = yield* Ref.make<readonly { readonly method: string; readonly url: string }[]>([]);
        const cloud = {
            connectorUrl: 'https://connector.contoso.example/teams',
            connectorHosts: ['regional.contoso.example'],
            openIdMetadataUrl: 'https://identity.contoso.example/openid',
            issuer: 'https://identity.contoso.example',
            loginUrl: 'https://login.contoso.example',
            connectorScope: 'https://connector.contoso.example/.default',
            fileHostSuffixes: ['.files.contoso.example'],
            redirectHosts: ['media.contoso.example'],
        };
        const http = HttpClient.make((request) => Ref.update(requests, Array.append({ method: request.method, url: request.url })).pipe(Effect.as(HttpClientResponse.fromWeb(request, Response.json(request.url.includes('/oauth2/') ? { access_token: 'fixture-token', expires_in: 3600 } : { id: 'document' })))));
        const teamsLayer = Teams.layerFromConfig({ cloud }).pipe(Layer.provide(Layer.mergeAll(Chat.layer, crypto, Layer.succeed(HttpClient.HttpClient, http), ConfigProvider.layer(ConfigProvider.fromUnknown({ teams: { appId: 'app-id', tenantId: 'tenant-id', clientSecret: 'fixture-config' } })))));
        const result = yield* TeamsChat.TeamsChat.use((teams) => Effect.all([teams.call('GET', '/v3/conversations/one'), teams.call('GET', '/v3/conversations/two', undefined, { serviceUrl: 'https://regional.contoso.example/teams' })], { concurrency: 1 })).pipe(Effect.provide(teamsLayer));
        assert.deepStrictEqual(result, [{ id: 'document' }, { id: 'document' }]);
        assert.deepStrictEqual(yield* Ref.get(requests), [
            { method: 'POST', url: 'https://login.contoso.example/tenant-id/oauth2/v2.0/token' },
            { method: 'GET', url: 'https://connector.contoso.example/teams/v3/conversations/one' },
            { method: 'GET', url: 'https://regional.contoso.example/teams/v3/conversations/two' },
        ]);
    }),
);

it.effect(
    'Telegram remembers migration across opened stores and retries only at the migrated address',
    Effect.fnUntraced(function* () {
        const original = TelegramChat.thread(-42);
        const migrated = TelegramChat.thread(-10_084);
        const attempts = yield* Ref.make<readonly string[]>([]);
        const notices = yield* Ref.make<readonly (readonly string[])[]>([]);
        const store = yield* Telegram.MigrationStore.make({ storeId: 'migrations', onMigrated: (from, to) => Ref.update(notices, Array.append([from.id, to.id])) });
        const migration = new ChatError.ChatError({ platform: 'telegram', op: 'post', reason: new ChatError.NotFound({ detail: 'chat_migrated', cause: new TelegramBotApi.TelegramChatMigrated({ thread: migrated }) }) });
        const send = (address: typeof original) => Ref.update(attempts, Array.append(address.id)).pipe(Effect.andThen(address.id === original.id ? Effect.fail(migration) : Effect.succeed('delivered')));
        assert.deepStrictEqual(yield* store.resolve(original), original);
        assert.strictEqual(yield* store.withRemap(original, send), 'delivered');
        const reopened = yield* Telegram.MigrationStore.make({ storeId: 'migrations' });
        assert.strictEqual(yield* reopened.withRemap(original, send), 'delivered');
        assert.deepStrictEqual(yield* Ref.get(attempts), [original.id, migrated.id, migrated.id]);
        assert.deepStrictEqual(yield* Ref.get(notices), [[original.id, migrated.id]]);
        const unrelated = TelegramChat.thread(-123);
        const missing = new ChatError.ChatError({ platform: 'telegram', op: 'post', reason: new ChatError.NotFound({ detail: 'chat_not_found' }) });
        assert.strictEqual(yield* Effect.flip(reopened.withRemap(unrelated, () => Effect.fail(missing))), missing);
        assert.deepStrictEqual(yield* reopened.resolve(unrelated), unrelated);
    }, Effect.provide(Persistence.layerBackingMemory)),
);

it.effect(
    'WhatsApp customer window is open strictly less than 24 hours after inbound traffic, and can be reset or cleared per thread',
    Effect.fnUntraced(function* () {
        const first = WhatsAppChat.thread({ phoneNumberId: '123', user: '1111' });
        const second = WhatsAppChat.thread({ phoneNumberId: '123', user: '2222' });
        const store = yield* WhatsApp.CustomerWindow.make({ storeId: 'window' });
        assert.deepStrictEqual(yield* store.remaining(first), Option.none());
        yield* store.recordInbound(first);
        yield* TestClock.adjust('86399 seconds');
        assert.deepStrictEqual(yield* store.remaining(first), Option.some(Duration.seconds(1)));
        assert.isTrue(yield* store.isOpen(first));
        yield* store.recordInbound(second);
        yield* TestClock.adjust('1 second');
        assert.isFalse(yield* store.isOpen(first));
        assert.deepStrictEqual(yield* store.remaining(first), Option.none());
        assert.isTrue(yield* store.isOpen(second));
        yield* store.recordInbound(first);
        assert.deepStrictEqual(yield* store.remaining(first), Option.some(Duration.hours(24)));
        yield* store.clear(first);
        assert.isFalse(yield* store.isOpen(first));
        assert.isTrue(yield* store.isOpen(second));
    }, Effect.provide(Persistence.layerBackingMemory)),
);

it.effect.each([
    { label: 'open window', local: true, inbound: 1, fault: undefined, fallback: template, status: 'message', templates: [], writes: ['ok'], open: true },
    { label: 'locally closed window', local: true, inbound: 0, fault: undefined, fallback: template, status: 'template', templates: [template], writes: [], open: false },
    { label: 'provider reports expiry', local: false, inbound: 1, fault: new ChatError.Forbidden({ detail: WhatsAppChat.outsideWindow }), fallback: template, status: 'template', templates: [template], writes: ['Forbidden'], open: false },
    { label: 'closed without an approved template', local: true, inbound: 0, fault: undefined, fallback: undefined, status: 'WindowExpired', templates: [], writes: [], open: false },
])(
    'chooses WhatsApp transport for $label',
    Effect.fnUntraced(
        function* ({ local, inbound, fault, fallback, status, templates, writes, open }) {
            const fake = yield* ChatTest.ChatTest;
            const thread = yield* fake.makeThread();
            const sent = yield* Ref.make<readonly WhatsAppChat.Template[]>([]);
            const whatsapp = WhatsAppChat.WhatsAppChat.of({
                phoneNumberId: '123',
                markRead: () => Effect.die('unused markRead'),
                receive: () => Effect.die('unused receive'),
                sendTemplate: (address, content) =>
                    Ref.update(sent, Array.append(content)).pipe(
                        Effect.andThen(DateTime.now),
                        Effect.map((timestamp) => ({ id: 'template-7', thread: address, timestamp })),
                    ),
            });
            const store = yield* WhatsApp.CustomerWindow.make({ storeId: 'send', enforceLocalWindow: local });
            yield* Effect.replicateEffect(store.recordInbound(thread), inbound, { discard: true });
            yield* Option.fromUndefinedOr(fault).pipe(
                Option.map((reason) => fake.failNext('post', reason)),
                Effect.transposeOption,
            );
            const result = yield* store.sendOrTemplate(thread, { markdown: 'status' }, fallback).pipe(Effect.provideService(WhatsAppChat.WhatsAppChat, whatsapp), Effect.result);
            const messages = yield* fake.messages(thread);
            assert.strictEqual(
                Result.match(result, {
                    onSuccess: ({ transport, posted }) => {
                        assert.deepStrictEqual(posted.thread, thread);
                        assert.strictEqual(posted.id, transport === 'message' ? messages[0]?.id : 'template-7');
                        return transport;
                    },
                    onFailure: (error) => (error._tag === 'ChatError' || error._tag === 'ChatDispatchError' ? error.reason._tag : error._tag),
                }),
                status,
            );
            assert.deepStrictEqual(yield* Ref.get(sent), templates);
            assert.deepStrictEqual(
                (yield* fake.calls).filter(({ op }) => op === 'post').map(({ outcome }) => outcome),
                writes,
            );
            assert.strictEqual(yield* store.isOpen(thread), open);
        },
        Effect.provide(Layer.merge(Persistence.layerBackingMemory, ChatTest.layer({ platform: 'whatsapp' }))),
    ),
);

it.effect(
    'WhatsApp identity updates map phone and previous user identifiers onto the new canonical thread without affecting another account',
    Effect.fnUntraced(function* () {
        const account = '123';
        const phone = '15551234567';
        const old = WhatsAppChat.thread({ phoneNumberId: account, user: 'US.123' });
        const oldPhone = WhatsAppChat.thread({ phoneNumberId: account, user: phone });
        const next = WhatsAppChat.thread({ phoneNumberId: account, user: 'US.456' });
        const elsewhere = WhatsAppChat.thread({ phoneNumberId: '345', user: phone });
        const changes = yield* Ref.make<readonly WhatsAppUpdate.UserIdChanged[]>([]);
        const directory = yield* WhatsApp.IdentityDirectory.make({ storeId: 'directory', onUserIdChanged: (update) => Ref.update(changes, Array.append(update)) });
        yield* directory.handleUpdate(WhatsAppUpdate.Alias.make({ thread: old, phone, userId: 'US.123', messageId: 'message', status: 'delivered', raw: {} }));
        assert.deepStrictEqual(yield* directory.resolveCanonical(oldPhone), old);
        const changed = WhatsAppUpdate.UserIdChanged.make({ thread: next, id: 'change', change: 'user_changed_user_id', userId: 'US.456', previousUserId: 'US.123', previousPhone: phone, phone, raw: {} });
        yield* directory.handleUpdate(changed);
        assert.deepStrictEqual(yield* Effect.forEach([old, oldPhone, next, elsewhere], directory.resolveCanonical), [next, next, next, elsewhere]);
        assert.deepStrictEqual(yield* directory.identity(oldPhone), Option.some({ phone, userId: 'US.456', canonicalThread: next }));
        assert.deepStrictEqual(yield* Ref.get(changes), [changed]);
    }, Effect.provide(Persistence.layerBackingMemory)),
);
