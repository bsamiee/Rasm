import { SlackChat } from '@effect/chat-slack';
import { assert, it } from '@effect/vitest';
import { tenantLayerMap } from '@rasm/chat/tenant-layer-map';
import { Array, Effect, Layer, Redacted, Ref } from 'effect';
import { Chat } from 'effect/chat';
import { HttpClient, HttpClientResponse } from 'effect/http';

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'posts for each of two live tenants with the token of its own workspace',
    Effect.fnUntraced(function* () {
        const tokens = yield* Ref.make(Array.empty<string | undefined>());
        const slack = HttpClient.make((request) => Ref.update(tokens, Array.append(request.headers['authorization'])).pipe(Effect.as(HttpClientResponse.fromWeb(request, Response.json({ ok: true, ts: '1700000000.000100', channel: 'C1' })))));
        const tenants = yield* tenantLayerMap((teamId: string) => SlackChat.layer({ botToken: Redacted.make(`xoxb-${teamId}`), teamId })).pipe(Effect.provideService(HttpClient.HttpClient, slack));
        const [first, second] = yield* Effect.all([tenants.contextEffect('T1'), tenants.contextEffect('T2')]);
        yield* Effect.forEach([['T1', first] as const, ['T2', second] as const], ([team, context]) => Chat.Chat.use((chat) => chat.post(SlackChat.thread({ team, channel: 'C1' }), { markdown: 'hello' })).pipe(Effect.provide(Layer.succeedContext(context))));
        assert.deepStrictEqual(yield* Ref.get(tokens), ['Bearer xoxb-T1', 'Bearer xoxb-T2']);
    }),
);
