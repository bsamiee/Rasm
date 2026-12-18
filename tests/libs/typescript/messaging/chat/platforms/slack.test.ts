import { SlackChat, SlackWebApi } from '@effect/chat-slack';
import { assert, layer } from '@effect/vitest';
import { Slack } from '@rasm/chat/platforms/slack';
import { Array, Effect, Ref } from 'effect';
import { Chat, ChatError, ChatTest } from 'effect/chat';

// --- [CONSTANTS] -----------------------------------------------------------------------

const stamp = { eventType: 'document_saved', payload: { document: '9' } };

// --- [OPERATIONS] ----------------------------------------------------------------------

const makeSlackService = (findPosts: SlackChat.SlackChat['Service']['findPosts']) => SlackChat.SlackChat.of({ teamId: 'work', botUserId: Effect.die('unused botUserId'), botId: Effect.die('unused botId'), user: () => Effect.die('unused user'), interaction: () => Effect.die('unused interaction'), findPosts });

// --- [COMPOSITION] ---------------------------------------------------------------------

layer(ChatTest.layer({ platform: 'slack' }), { buildPerTest: true })('Slack', (it) => {
    it.effect.each([
        { label: 'a direct post', failures: [], recovered: false, searches: [], writes: ['ok'] },
        { label: 'an uncertain write that landed', failures: [new ChatError.Transport({ retry: 'uncertain' })], recovered: true, searches: [{ metadata: stamp, after: 'previous' }], writes: ['Transport'] },
    ])(
        'returns the posted message without writing it twice after $label',
        Effect.fnUntraced(function* ({ failures, recovered, searches: expectedSearches, writes }) {
            const fake = yield* ChatTest.ChatTest;
            const thread = yield* fake.makeThread();
            const searches = yield* Ref.make<readonly { readonly metadata: SlackChat.SlackMetadata; readonly after: string | undefined }[]>([]);
            const slack = makeSlackService((address, metadata, options) => Ref.update(searches, Array.append({ metadata, after: options?.after })).pipe(Effect.andThen(fake.messages(address))));
            yield* Effect.forEach(failures, (reason) => fake.failNext('post', reason, { landed: true }), { discard: true });
            const result = yield* Slack.postIdempotent(thread, { markdown: 'saved document' }, { metadata: stamp, after: 'previous' }).pipe(Effect.provideService(SlackChat.SlackChat, slack));
            const messages = yield* fake.messages(thread);
            assert.deepStrictEqual(
                messages.map(({ text }) => text),
                ['saved document'],
            );
            assert.strictEqual(result.recovered, recovered);
            assert.strictEqual(result.posted.id, messages[0]?.id);
            assert.deepStrictEqual(result.posted.thread, thread);
            assert.deepStrictEqual(yield* Ref.get(searches), expectedSearches);
            assert.deepStrictEqual(
                (yield* fake.calls).filter(({ op }) => op === 'post').map(({ outcome }) => outcome),
                writes,
            );
        }),
    );

    it.effect.each([
        { label: 'an uncertain write with no matching post', failure: new ChatError.Transport({ retry: 'uncertain' }), found: Effect.succeed([]), searches: [{ metadata: stamp, after: 'previous' }], writes: ['Transport'] },
        {
            label: 'an uncertain write whose recovery search fails',
            failure: new ChatError.Transport({ retry: 'uncertain' }),
            found: Effect.fail(new ChatError.ChatError({ platform: 'slack', op: 'findPosts', reason: new ChatError.PlatformUnavailable({ retry: 'retry' }) })),
            searches: [{ metadata: stamp, after: 'previous' }],
            writes: ['Transport'],
        },
        { label: 'a certain refusal', failure: new ChatError.Forbidden({ detail: 'denied' }), found: Effect.succeed([]), searches: [], writes: ['Forbidden'] },
    ])(
        'preserves the original error after $label',
        Effect.fnUntraced(function* ({ failure, found, searches: expectedSearches, writes }) {
            const fake = yield* ChatTest.ChatTest;
            const thread = yield* fake.makeThread();
            const searches = yield* Ref.make<readonly { readonly metadata: SlackChat.SlackMetadata; readonly after: string | undefined }[]>([]);
            const slack = makeSlackService((_address, metadata, options) => Ref.update(searches, Array.append({ metadata, after: options?.after })).pipe(Effect.andThen(found)));
            yield* fake.failNext('post', failure);
            const actual = yield* Effect.flip(Slack.postIdempotent(thread, { markdown: 'saved document' }, { metadata: stamp, after: 'previous' }).pipe(Effect.provideService(SlackChat.SlackChat, slack)));
            assert.deepStrictEqual(actual.reason, failure);
            assert.deepStrictEqual(yield* fake.messages(thread), []);
            assert.deepStrictEqual(yield* Ref.get(searches), expectedSearches);
            assert.deepStrictEqual(
                (yield* fake.calls).filter(({ op }) => op === 'post').map(({ outcome }) => outcome),
                writes,
            );
        }),
    );

    it.effect.each([
        { label: 'message deletion succeeds', refusals: [], messageDeleted: true, remainingMessages: [] },
        { label: 'message deletion fails', refusals: [new ChatError.Forbidden({ detail: 'cant_delete' })], messageDeleted: false, remainingMessages: ['incomplete'] },
    ])(
        'attempts every orphan file cleanup when $label',
        Effect.fnUntraced(function* ({ refusals, messageDeleted, remainingMessages }) {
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
            yield* Effect.forEach(refusals, (refusal) => fake.failNext('delete', refusal), { discard: true });
            const reports = yield* Ref.make<readonly Effect.Success<ReturnType<typeof Slack.cleanupAttachFailure>>[]>([]);
            const actual = yield* Effect.flip(Slack.postWithOrphanCleanup(thread, { markdown: 'incomplete' }, (report) => Ref.update(reports, Array.append(report))).pipe(Effect.provideService(SlackWebApi.SlackWebApi, api)));
            assert.strictEqual(actual.reason, reason);
            assert.deepStrictEqual(
                (yield* fake.messages(thread)).map(({ text }) => text),
                remainingMessages,
            );
            assert.deepStrictEqual(yield* Ref.get(deleted), [
                { method: 'files.delete', body: { file: 'f1' }, options: { write: true } },
                { method: 'files.delete', body: { file: 'f2' }, options: { write: true } },
                { method: 'files.delete', body: { file: 'f3' }, options: { write: true } },
            ]);
            assert.deepStrictEqual(yield* Ref.get(reports), [{ thread, messageId: orphan.id, messageDeleted, deletedFileIds: ['f1', 'f3'], failedFileIds: ['f2'] }]);
        }),
    );

    it.effect(
        'skips orphan cleanup when a post fails without a SlackAttachFailed cause',
        Effect.fnUntraced(function* () {
            const fake = yield* ChatTest.ChatTest;
            const thread = yield* fake.makeThread();
            const reason = new ChatError.Forbidden({ detail: 'channel_not_found' });
            yield* fake.failNext('post', reason);
            const api = SlackWebApi.SlackWebApi.of({ call: () => Effect.die('unexpected cleanup call') });
            const actual = yield* Effect.flip(Slack.postWithOrphanCleanup(thread, { markdown: 'ignored' }, () => Effect.die('unexpected cleanup callback')).pipe(Effect.provideService(SlackWebApi.SlackWebApi, api)));
            assert.strictEqual(actual.reason, reason);
        }),
    );
});
