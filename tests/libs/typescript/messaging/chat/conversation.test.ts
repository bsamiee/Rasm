import { assert, layer } from '@effect/vitest';
import { assertSome } from '@effect/vitest/utils';
import { Conversation } from '@rasm/chat/conversation';
import { Array, Deferred, Effect, Fiber, Layer, Option, Ref, Schema, Stream, Struct } from 'effect';
import { LanguageModel, Prompt, Response, Tool, Toolkit } from 'effect/ai';
import { Chat, ChatError, ChatInteraction, ChatTest } from 'effect/chat';

// --- [FIXTURES] ------------------------------------------------------------------------

const file = (name: string, content: readonly number[] = [65, 66]) => ({ name, contentType: 'text/plain', content: Uint8Array.from(content) });
const user = (text: string, ...files: readonly Prompt.FilePart[]) => Prompt.userMessage({ content: [Prompt.textPart({ text }), ...files] });
const plain = { formatUserMessage: ({ text }: { readonly text: string }) => text };

const open = Effect.fnUntraced(function* (kind?: Parameters<ChatTest.ChatTest['Service']['makeThread']>[0]) {
    const fake = yield* ChatTest.ChatTest;
    const thread = yield* fake.makeThread(kind);
    return { fake, thread, conversation: new Conversation({ thread }), texts: Effect.map(fake.messages(thread), (messages) => messages.map(({ text }) => text)) };
});

const asking = Layer.effect(
    LanguageModel.LanguageModel,
    LanguageModel.make({
        generateText: () => Effect.succeed([{ type: 'text', text: 'Reviewed' }]),
        streamText: () => Stream.make({ type: 'text-start', id: 't' } as const, { type: 'text-delta', id: 't', delta: 'I need to review it' } as const, { type: 'text-end', id: 't' } as const, { type: 'tool-call', id: 't9', name: 'review', params: { document: '9' } } as const),
    }),
);

const decided = Effect.fnUntraced(function* (options?: Parameters<typeof Conversation.layerApprovals>[1]) {
    const decisions = yield* Ref.make(Array.empty<readonly [typeof Conversation.Decision.Type, Prompt.ToolMessage]>());
    return { decisions, approvals: Conversation.layerApprovals((...decision) => Ref.update(decisions, Array.append(decision)), options).pipe(Layer.provideMerge(ChatInteraction.layer())) };
});

// --- [TESTS] ---------------------------------------------------------------------------

layer(ChatTest.layer(), { buildPerTest: true })('Conversation', (methods) => {
    methods.effect(
        'reads the latest messages in order, behind the opener they leave out',
        Effect.fnUntraced(function* () {
            const { fake, thread, conversation } = yield* open('thread');
            const opener = Option.getOrThrow(yield* Chat.Chat.use((chat) => chat.opener(thread)));
            yield* fake.userPosts(thread, { authorId: 'alice', text: 'old' });
            yield* Chat.Chat.use((chat) => chat.post(thread, { markdown: 'answer' }));
            yield* fake.userPosts(thread, { authorId: 'bob', text: 'new' });
            const { prompt } = yield* conversation.readPrompt({ system: 'Be concise', maxMessages: 2 });
            assert.deepStrictEqual(prompt.content, [Prompt.systemMessage({ content: 'Be concise' }), user(`[${opener.author.name ?? opener.author.id}]: ${opener.text}`), Prompt.assistantMessage({ content: [Prompt.textPart({ text: 'answer' })] }), user('[bob]: new')]);
            const { messages } = yield* conversation.readPrompt({ maxMessages: 1, includeOpener: false });
            assert.deepStrictEqual(
                messages.map(({ text }) => text),
                ['new'],
            );
            assert.strictEqual((yield* conversation.readPrompt({ maxMessages: 4 })).messages.length, 4);
        }),
    );

    methods.effect(
        'spends one file budget on the files it takes, the latest message first, naming why each other was left out',
        Effect.fnUntraced(function* () {
            const { fake, thread, conversation } = yield* open();
            yield* fake.userPosts(thread, { text: 'first', files: [file('old.txt')] });
            yield* fake.userPosts(thread, { text: '', files: [file('ignored.bin'), file('large.txt', [1, 2, 3]), file('report.txt')] });
            const { prompt, skippedAttachments } = yield* conversation.readPrompt({ ...plain, attachments: { maxSize: 2, maxFiles: 1, accept: ({ name }) => name?.endsWith('.txt') === true } });
            assert.deepStrictEqual(
                skippedAttachments.map(({ attachment, reason }) => [attachment.name, reason._tag]),
                [
                    ['old.txt', 'OverLimit'],
                    ['ignored.bin', 'Filtered'],
                    ['large.txt', 'TooLarge'],
                ],
            );
            assert.deepStrictEqual(prompt.content, [user('first'), Prompt.userMessage({ content: [Prompt.filePart({ mediaType: 'text/plain', fileName: 'report.txt', data: Uint8Array.of(65, 66) })] })]);
        }),
    );

    methods.effect(
        'keeps the text of a message whose file fails to download, with the failure',
        Effect.fnUntraced(function* () {
            const { fake, thread, conversation } = yield* open();
            yield* fake.userPosts(thread, { text: 'keep', files: [file('report.txt')] });
            const missing = new ChatError.NotFound({ detail: 'attachment_not_found' });
            yield* fake.failNext('download', missing);
            const { prompt, skippedAttachments } = yield* conversation.readPrompt({ ...plain, attachments: { maxSize: '1 MiB' } });
            assert.deepStrictEqual([prompt.content, skippedAttachments.map(({ reason }) => reason._tag === 'Failed' && reason.error.reason)], [[user('keep')], [missing]]);
        }),
    );

    methods.effect(
        'streams text into the thread and gives each approval request the tool it is for, ready to ask under the reply',
        Effect.fnUntraced(function* () {
            const { conversation, texts } = yield* open();
            const usage = new Response.Usage({ inputTokens: {}, outputTokens: {} });
            const call = Response.makePart('tool-call', { id: 't9', name: 'review', params: { document: '9' }, providerExecuted: false });
            const reply = yield* conversation.reply(
                Stream.make(
                    Response.makePart('text-start', { id: 't' }),
                    Response.makePart('text-delta', { id: 't', delta: 'First ' }),
                    call,
                    Response.toolApprovalRequestPart({ approvalId: 'a1', toolCallId: 't9' }),
                    Response.makePart('text-delta', { id: 't', delta: 'second' }),
                    Response.makePart('finish', { reason: 'tool-calls', usage }),
                    Response.makePart('finish', { reason: 'stop', usage }),
                ),
            );
            assert.deepStrictEqual([yield* texts, reply.toolCalls], [['First second'], [call]]);
            assertSome(reply.finishReason, 'stop');
            yield* Effect.forEach(reply.approvalRequests, (request) => conversation.requestApproval({ ...request, summary: 'Check it', edit: reply.markdown.parts.at(-1) }));
            assert.deepStrictEqual(yield* texts, ['First second\n\nTool `review` (`t9`) requires approval.\n\nCheck it']);
        }),
    );

    methods.effect(
        'lets a model run the tool it asked for once its own words and the decision are put to it',
        Effect.fnUntraced(function* () {
            const { fake, conversation } = yield* open();
            const reviewed = yield* Ref.make(Array.empty<string>());
            const toolkit = Toolkit.make(Tool.make('review', { parameters: Schema.Struct({ document: Schema.String }), success: Schema.String, needsApproval: true }));
            const handlers = toolkit.toLayer({ review: ({ document }) => Effect.as(Ref.update(reviewed, Array.append(document)), 'fine') });
            const reply = yield* conversation.reply(LanguageModel.streamText({ prompt: 'Review document 9', toolkit })).pipe(Effect.provide([asking, handlers]));
            const [messageId] = yield* Effect.forEach(reply.approvalRequests, (request) => Effect.map(conversation.requestApproval(request), Struct.get('messageId')));
            const { decisions, approvals } = yield* decided();
            yield* fake.click(messageId ?? 'nothing asked', 'tool_approve', { userId: 'reviewer' }).pipe(
                Effect.flatMap((click) => fake.interact(click)),
                Effect.provide(approvals),
            );
            assert.deepStrictEqual(yield* Ref.get(reviewed), []);
            const answers = (yield* Ref.get(decisions)).map(([, message]) => message);
            yield* LanguageModel.generateText({ prompt: Prompt.concat(reply.prompt, Prompt.fromMessages(answers)), toolkit }).pipe(Effect.provide([asking, handlers]));
            assert.deepStrictEqual(yield* Ref.get(reviewed), ['9']);
        }),
    );

    methods.effect(
        'ends a reply at the stop signal, keeping the text already streamed',
        Effect.fnUntraced(function* () {
            const { conversation, texts } = yield* open();
            const [entered, stop] = yield* Effect.all([Deferred.make<undefined>(), Deferred.make<void>()]);
            const parts = Stream.make(Response.makePart('text-delta', { id: 't', delta: 'Partial draft' })).pipe(Stream.concat(entered.pipe(Deferred.succeed(undefined), Effect.andThen(Effect.never), Stream.fromEffect)));
            const reply = yield* conversation.reply(parts, { stopSignal: Deferred.await(stop) }).pipe(Effect.forkChild);
            yield* Deferred.await(entered);
            yield* Deferred.succeed(stop, undefined);
            assert.deepStrictEqual([(yield* Fiber.join(reply)).finishReason, yield* texts], [Option.none(), ['Partial draft']]);
        }),
    );

    methods.effect.each([
        { button: 'tool_approve', approved: true },
        { button: 'tool_reject', approved: false },
    ])(
        'reads a click on $button as a decision of its user, with the message a model is answered with',
        Effect.fnUntraced(function* ({ button, approved }) {
            const { fake, thread, conversation } = yield* open();
            const { messageId } = yield* conversation.requestApproval({ approvalId: 'approval-9', toolCallId: 'call-5' });
            const { decisions, approvals } = yield* decided();
            yield* fake.click(messageId, button, { userId: 'reviewer' }).pipe(
                Effect.flatMap((click) => fake.interact(click)),
                Effect.provide(approvals),
            );
            assert.deepStrictEqual(yield* Ref.get(decisions), [[{ approvalId: 'approval-9', approved, userId: 'reviewer', thread, messageId }, Prompt.toolMessage({ content: [Prompt.toolApprovalResponsePart({ approvalId: 'approval-9', approved })] })]]);
        }),
    );

    methods.effect(
        'asks for the reason of a rejection and decides once it is given',
        Effect.fnUntraced(function* () {
            const { fake, conversation } = yield* open();
            const { messageId } = yield* conversation.requestApproval({ approvalId: 'approval-9', toolCallId: 'call-5' });
            const { decisions, approvals } = yield* decided({ rejection: { title: 'Reject tool call', label: 'Why?' } });
            yield* Effect.gen(function* () {
                const click = yield* fake.click(messageId, 'tool_reject', { userId: 'reviewer' });
                const opened = yield* Effect.flatMap(fake.interact(click), Schema.decodeUnknownEffect(ChatInteraction.OpenModal));
                assert.deepStrictEqual(yield* Ref.get(decisions), []);
                yield* fake.interact(yield* fake.submit(click, opened, { reason: 'Wrong document' }, { userId: 'reviewer' }));
            }).pipe(Effect.provide(approvals));
            assert.deepStrictEqual(
                (yield* Ref.get(decisions)).map(([{ approvalId, approved, reason }]) => [approvalId, approved, reason]),
                [['approval-9', false, 'Wrong document']],
            );
        }),
    );
});

layer(ChatTest.layer({ capabilities: [] }), { buildPerTest: true })('Conversation on a platform with text alone', (methods) => {
    methods.effect(
        'reads the messages it is given, trying no download',
        Effect.fnUntraced(function* () {
            const { fake, thread, conversation } = yield* open();
            yield* fake.userPosts(thread, { text: 'document', files: [file('report.txt')] });
            const { prompt, skippedAttachments } = yield* conversation.readPrompt({ ...plain, fallbackMessages: yield* fake.messages(thread), attachments: { maxSize: 2 } });
            assert.deepStrictEqual([prompt.content, skippedAttachments.map(({ reason }) => reason._tag), yield* fake.calls], [[user('document')], ['Unsupported'], []]);
        }),
    );

    methods.effect(
        'asks for approval in a message of its own that names both answers',
        Effect.fnUntraced(function* () {
            const { conversation, texts } = yield* open();
            const { degraded } = yield* conversation.requestApproval({ approvalId: 'a', toolCallId: 'call', labels: { approve: 'Allow', reject: 'Refuse' }, edit: { messageId: 'missing', markdown: 'reply' } });
            assert.deepStrictEqual([degraded, yield* texts], [['buttons'], ['Tool call `call` requires approval.\n\n- Allow\n- Refuse']]);
        }),
    );
});
