import { SlackChat, SlackWebApi } from '@effect/chat-slack';
import { assert, it } from '@effect/vitest';
import { Slack } from '@rasm/chat/platforms/slack';
import { Array, Effect, Option, Ref, Result } from 'effect';
import { Chat, ChatError, ChatTest } from 'effect/chat';

// --- [CONSTANTS] -----------------------------------------------------------------------

const stamp = { eventType: 'document_saved', payload: { document: '9' } };

// --- [OPERATIONS] ----------------------------------------------------------------------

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
