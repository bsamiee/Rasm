import { SlackChat } from '@effect/chat-slack';
import { assert, it } from '@effect/vitest';
import { slackPostOnce } from '@rasm/chat/platforms/slack-post-once';
import { Array, Effect, Formatter, Layer, Logger, MutableHashMap, MutableRef, Option, Redacted, Result, Schema } from 'effect';
import { Chat } from 'effect/chat';
import { HttpClient, HttpClientRequest, HttpClientResponse } from 'effect/http';
import { TestConsole } from 'effect/testing';

// --- [FIXTURES] ------------------------------------------------------------------------

const thread = SlackChat.thread({ team: 'T1', channel: 'C1' });
const metadata = { eventType: 'export_finished', payload: { export: '9' } };
const files = [{ name: 'export.txt', contentType: 'text/plain', content: Uint8Array.of(65) }];
const parseMetadata = Schema.decodeSync(Schema.fromJsonString(Schema.Unknown));

const openSlack = (failures: Readonly<Record<string, readonly ('lost' | 'refused')[]>>) => {
    const messages = MutableHashMap.empty<string, { readonly text: string; readonly files: string; readonly metadata: unknown }>();
    const uploads = MutableRef.make(Array.empty<string>());
    const left = MutableRef.make(failures);
    const methods: Readonly<Record<string, (field: (name: string) => string) => object>> = {
        'auth.test': () => ({ user_id: 'UBOT', bot_id: 'BBOT' }),
        'files.getUploadURLExternal': () => {
            const file_id = `F${MutableRef.updateAndGet(uploads, (held) => [...held, `F${held.length + 1}`]).length}`;
            return { file_id, upload_url: `https://files.slack.com/upload/${file_id}` };
        },
        'files.completeUploadExternal': () => ({ files: [] }),
        'files.delete': (field) => {
            MutableRef.update(
                uploads,
                Array.filter((held) => held !== field('file')),
            );
            return {};
        },
        'chat.postMessage': (field) => {
            MutableHashMap.set(messages, '1700000000.000100', { text: field('text'), files: '[]', metadata: parseMetadata(field('metadata')) });
            return { ts: '1700000000.000100', channel: 'C1' };
        },
        'chat.update': (field) => {
            MutableHashMap.modify(messages, field('ts'), (held) => ({ ...held, files: field('file_ids') }));
            return { ts: field('ts') };
        },
        'chat.delete': (field) => {
            const held = MutableHashMap.has(messages, field('ts'));
            MutableHashMap.remove(messages, field('ts'));
            return held ? {} : { ok: false, error: 'message_not_found' };
        },
        'conversations.history': () => ({ messages: Array.fromIterable(messages).map(([ts, held]) => ({ type: 'message', ts, user: 'UBOT', bot_id: 'BBOT', text: held.text, metadata: held.metadata })) }),
    };
    const answer = Effect.fnUntraced(function* (request: HttpClientRequest.HttpClientRequest) {
        const web = yield* Effect.orDie(HttpClientRequest.toWeb(request));
        const form = new URLSearchParams(yield* Effect.promise(() => web.text()));
        const name = request.url.replace('https://slack.com/api/', '');
        const [failure, ...rest] = MutableRef.get(left)[name] ?? [];
        MutableRef.update(left, (held) => ({ ...held, [name]: rest }));
        const answered = failure === 'refused' ? { ok: false, error: 'cant_do' } : { ok: true, ...methods[name]?.((field) => form.get(field) ?? 'null') };
        return failure === 'lost' ? new Response(null, { status: 500 }) : Response.json(answered);
    });
    const http = HttpClient.make((request) => Effect.map(answer(request), (response) => HttpClientResponse.fromWeb(request, response)));
    return {
        state: Effect.sync(() => ({ messages: Array.fromIterable(MutableHashMap.values(messages)).map((held) => [held.text, held.files]), uploads: MutableRef.get(uploads) })),
        slack: SlackChat.layer({ botToken: Redacted.make('xoxb-1'), teamId: 'T1' }).pipe(Layer.provideMerge(Chat.layer), Layer.provide(Layer.succeed(HttpClient.HttpClient, http))),
    };
};

// --- [TESTS] ---------------------------------------------------------------------------

it.effect.each<{ readonly label: string; readonly failures: Parameters<typeof openSlack>[0]; readonly content?: object; readonly options?: object; readonly outcome: unknown; readonly messages: readonly (readonly string[])[]; readonly uploads?: readonly string[]; readonly warned?: string }>([
    { label: 'reports a post Slack answered', failures: {}, outcome: false, messages: [['done', '[]']] },
    { label: 'finds a post whose answer was lost', failures: { 'chat.postMessage': ['lost'] }, outcome: true, messages: [['done', '[]']] },
    { label: 'leaves a lost answer uncertain where nothing marks the post', failures: { 'chat.postMessage': ['lost'] }, options: {}, outcome: 'uncertain', messages: [['done', '[]']] },
    { label: 'leaves a refusal as it is', failures: { 'chat.postMessage': ['refused'] }, outcome: 'denied', messages: [] },
    { label: 'takes back a post that landed without its files, so it can be sent again', failures: { 'chat.postMessage': ['lost'] }, content: { files }, outcome: 'retry', messages: [] },
    { label: 'takes back a message its files could not join', failures: { 'chat.update': ['refused'], 'chat.delete': ['lost'] }, content: { files }, outcome: 'denied', messages: [] },
    { label: 'keeps a post uncertain while its message cannot be taken back', failures: { 'chat.update': ['refused'], 'chat.delete': ['refused', 'refused'] }, content: { files }, outcome: 'uncertain', messages: [['done', '[]']], uploads: ['F1'], warned: 'Slack message left without its files' },
])(
    '$label',
    Effect.fnUntraced(function* ({ failures, content, options = { metadata }, outcome, messages, uploads = [], warned }) {
        const { slack, state } = openSlack(failures);
        const posted = yield* slackPostOnce(thread, { markdown: 'done', ...content }, options).pipe(Effect.provide([slack, Logger.layer([Logger.consoleLogFmt])]), Effect.result);
        assert.deepStrictEqual(Result.match(posted, { onSuccess: ({ recovered }): unknown => recovered, onFailure: ({ retry }) => retry }), outcome);
        assert.deepStrictEqual(yield* state, { messages: messages.map((held) => [...held]), uploads: [...uploads] });
        assert.deepStrictEqual(
            Option.map(Array.head(yield* TestConsole.logLines), (line) => Formatter.format(line).includes(warned ?? 'nothing')),
            warned === undefined ? Option.none() : Option.some(true),
        );
    }),
);
