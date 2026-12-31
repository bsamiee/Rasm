import { SlackChat } from '@effect/chat-slack';
import { assert, it } from '@effect/vitest';
import { postToSlackOnce } from '@rasm/chat/platforms/post-to-slack-once';
import { Array, Effect, Formatter, Layer, Logger, MutableHashMap, MutableRef, Option, Redacted, Ref, Result, Schema } from 'effect';
import { Chat } from 'effect/chat';
import { HttpClient, HttpClientRequest, HttpClientResponse } from 'effect/http';
import { TestConsole } from 'effect/testing';

// --- [OPERATIONS] ----------------------------------------------------------------------

const parseMetadata = Schema.decodeSync(Schema.fromJsonString(Schema.Unknown));

// --- [FIXTURES] ------------------------------------------------------------------------

const files = [{ name: 'export.txt', contentType: 'text/plain', content: Uint8Array.of(65) }];
const metadata = { eventType: 'export_finished', payload: { export: '9' } };
const thread = SlackChat.thread({ team: 'T1', channel: 'C1' });

const openSlack = (failures: Readonly<Record<string, readonly ('lost' | 'refused')[]>>) => {
    const messages = MutableHashMap.empty<string, { readonly text: string; readonly files: string; readonly metadata: unknown }>();
    const uploads = MutableRef.make(Array.empty<string>());
    const failuresByMethod = MutableRef.make(failures);

    const methods: Readonly<Record<string, (field: (name: string) => string) => object>> = {
        'auth.test': () => ({ user_id: 'UBOT', bot_id: 'BBOT' }),
        'files.getUploadURLExternal': () => {
            const file_id = `F${MutableRef.updateAndGet(uploads, (fileIds) => [...fileIds, `F${fileIds.length + 1}`]).length}`;
            return { file_id, upload_url: `https://files.slack.com/upload/${file_id}` };
        },
        'files.completeUploadExternal': () => ({ files: [] }),
        'files.delete': (field) => {
            MutableRef.update(
                uploads,
                Array.filter((fileId) => fileId !== field('file')),
            );
            return {};
        },
        'chat.postMessage': (field) => {
            MutableHashMap.set(messages, '1700000000.000100', { text: field('text'), files: '[]', metadata: parseMetadata(field('metadata')) });
            return { ts: '1700000000.000100', channel: 'C1' };
        },
        'chat.update': (field) => {
            MutableHashMap.modify(messages, field('ts'), (message) => ({ ...message, files: field('file_ids') }));
            return { ts: field('ts') };
        },
        'chat.delete': (field) => {
            const isPosted = MutableHashMap.has(messages, field('ts'));
            MutableHashMap.remove(messages, field('ts'));
            return isPosted ? {} : { ok: false, error: 'message_not_found' };
        },
        'conversations.history': () => ({ messages: Array.fromIterable(messages).map(([ts, message]) => ({ type: 'message', ts, user: 'UBOT', bot_id: 'BBOT', text: message.text, metadata: message.metadata })) }),
    };

    const answer = Effect.fnUntraced(function* (request: HttpClientRequest.HttpClientRequest) {
        const web = yield* Effect.orDie(HttpClientRequest.toWeb(request));
        const form = new URLSearchParams(yield* Effect.promise(() => web.text()));
        const name = request.url.replace('https://slack.com/api/', '');
        const [failure, ...rest] = MutableRef.get(failuresByMethod)[name] ?? [];
        MutableRef.update(failuresByMethod, (previousFailures) => ({ ...previousFailures, [name]: rest }));
        const slackAnswer = failure === 'refused' ? { ok: false, error: 'cant_do' } : { ok: true, ...methods[name]?.((field) => form.get(field) ?? 'null') };
        return failure === 'lost' ? new Response(null, { status: 500 }) : Response.json(slackAnswer);
    });

    const http = HttpClient.make((request) => Effect.map(answer(request), (response) => HttpClientResponse.fromWeb(request, response)));
    return {
        state: Effect.sync(() => ({ messages: Array.fromIterable(MutableHashMap.values(messages)).map((message) => [message.text, message.files]), uploads: MutableRef.get(uploads) })),
        slack: SlackChat.layer({ botToken: Redacted.make('xoxb-1'), teamId: 'T1' }).pipe(Layer.provideMerge(Chat.layer), Layer.provide(Layer.succeed(HttpClient.HttpClient, http))),
    };
};

// --- [TESTS] ---------------------------------------------------------------------------

it.effect.each<{ readonly label: string; readonly failures: Parameters<typeof openSlack>[0]; readonly content?: object; readonly options?: object; readonly outcome: unknown; readonly messages: readonly (readonly string[])[]; readonly uploads?: readonly string[]; readonly warned?: string; readonly discarded?: object }>(
    [
        { label: 'reports a post Slack answered', failures: {}, outcome: false, messages: [['done', '[]']] },
        { label: 'finds a post whose answer was lost', failures: { 'chat.postMessage': ['lost'] }, outcome: true, messages: [['done', '[]']] },
        { label: 'leaves a lost answer uncertain where nothing marks the post', failures: { 'chat.postMessage': ['lost'] }, options: {}, outcome: 'uncertain', messages: [['done', '[]']] },
        { label: 'leaves a refusal as it is', failures: { 'chat.postMessage': ['refused'] }, outcome: 'denied', messages: [] },
        { label: 'takes back a post that landed without its files, so it can be sent again', failures: { 'chat.postMessage': ['lost'] }, content: { files }, outcome: 'retry', messages: [], discarded: { messageDeleted: true, deletedFileIds: [], failedFileIds: [] } },
        { label: 'takes back a message its files could not join', failures: { 'chat.update': ['refused'], 'chat.delete': ['lost'] }, content: { files }, outcome: 'denied', messages: [], discarded: { messageDeleted: true, deletedFileIds: ['F1'], failedFileIds: [] } },
        {
            label: 'keeps a post uncertain while its message cannot be taken back',
            failures: { 'chat.update': ['refused'], 'chat.delete': ['refused', 'refused'] },
            content: { files },
            outcome: 'uncertain',
            messages: [['done', '[]']],
            uploads: ['F1'],
            warned: 'Slack message left without its files',
            discarded: { messageDeleted: false, deletedFileIds: [], failedFileIds: ['F1'] },
        },
        { label: 'keeps a post uncertain while Slack cannot be searched', failures: { 'chat.postMessage': ['lost'], 'conversations.history': ['lost'] }, outcome: 'uncertain', messages: [['done', '[]']] },
        { label: 'takes no post from before the send for it', failures: { 'chat.postMessage': ['lost'] }, options: { metadata, after: '1700000000.000100' }, outcome: 'uncertain', messages: [['done', '[]']] },
        {
            label: 'deletes every other file where one cannot go',
            failures: { 'chat.update': ['refused'], 'chat.delete': ['lost'], 'files.delete': ['refused'] },
            content: { files: [...files, ...files] },
            outcome: 'denied',
            messages: [],
            uploads: ['F1'],
            warned: 'Slack file left without its message',
            discarded: { messageDeleted: true, deletedFileIds: ['F2'], failedFileIds: ['F1'] },
        },
    ],
)(
    '$label',
    Effect.fnUntraced(function* ({ failures, content, options = { metadata }, outcome, messages, uploads = [], warned, discarded }) {
        const { slack, state } = openSlack(failures);
        const reports = yield* Ref.make(Array.empty<object>());
        const postResult = yield* postToSlackOnce(thread, { markdown: 'done', ...content }, { ...options, onDiscard: (report) => Ref.update(reports, Array.append(report)) }).pipe(Effect.provide([slack, Logger.layer([Logger.consoleLogFmt])]), Effect.result);
        assert.deepStrictEqual(Result.match(postResult, { onSuccess: ({ recovered }): unknown => recovered, onFailure: ({ retry }) => retry }), outcome);
        assert.deepStrictEqual(yield* state, { messages: messages.map((message) => [...message]), uploads: [...uploads] });
        assert.deepStrictEqual(yield* Ref.get(reports), discarded === undefined ? [] : [{ thread, messageId: '1700000000.000100', ...discarded }]);
        assert.deepStrictEqual(
            Option.map(Array.head(yield* TestConsole.logLines), (line) => Formatter.format(line).includes(warned ?? 'nothing')),
            warned === undefined ? Option.none() : Option.some(true),
        );
    }),
);
