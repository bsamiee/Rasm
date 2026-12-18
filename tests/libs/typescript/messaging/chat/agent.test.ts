import { assert, it, layer } from '@effect/vitest';
import { assertDefined, assertSome } from '@effect/vitest/utils';
import { Agent } from '@rasm/chat/agent';
import { Array, Deferred, Effect, Fiber, Layer, Option, Ref, Schema, Stream } from 'effect';
import { Prompt, Response } from 'effect/ai';
import { Chat, ChatError, ChatInteraction, ChatTest, type ChatUi } from 'effect/chat';

// --- [CONSTANTS] -----------------------------------------------------------------------

const actions = [
    {
        _tag: 'Select',
        id: 'color',
        placeholder: 'Color',
        options: [
            { label: 'Red', value: 'red' },
            { label: 'Blue', value: 'blue' },
        ],
    },
    { _tag: 'LinkButton', label: 'Guide', url: 'https://guide.example' },
    { _tag: 'Button', id: 'save', label: 'Save' },
] as const satisfies readonly ChatUi.Action[];

const report = { name: 'report.txt', contentType: 'text/plain', content: new Uint8Array([65, 66]) };

// --- [OPERATIONS] ----------------------------------------------------------------------

it.effect.each([
    { capabilities: ['buttons', 'selects', 'replyTo', 'files'] as const, limit: 3, markdown: 'Summary', inputActions: actions, selected: actions, lost: [] as const, text: 'Summary', quote: { messageId: 'old' }, files: [report] },
    { capabilities: ['buttons'] as const, limit: 1, markdown: 'Summary', inputActions: actions, selected: [actions[1]], lost: ['replyTo', 'files', 'selects', 'buttons'] as const, text: 'Summary\n\nAttachments unavailable on test: report.txt\n- Color: Red, Blue\n- Save', quote: undefined, files: [] },
    {
        capabilities: ['buttons', 'selects'] as const,
        limit: 0,
        markdown: 'Summary',
        inputActions: actions,
        selected: [],
        lost: ['replyTo', 'files', 'selects', 'buttons'] as const,
        text: 'Summary\n\nAttachments unavailable on test: report.txt\n- Color: Red, Blue\n- [Guide](https://guide.example)\n- Save',
        quote: undefined,
        files: [],
    },
    {
        capabilities: [] as const,
        limit: undefined,
        markdown: '',
        inputActions: [{ _tag: 'Select', id: 'kind', options: [{ label: 'Alpha', value: 'a' }] }] as const satisfies readonly ChatUi.Action[],
        selected: [],
        lost: ['replyTo', 'files', 'selects'] as const,
        text: 'Attachments unavailable on test: report.txt\n- Options: Alpha',
        quote: undefined,
        files: [],
    },
])(
    'degrades unsupported content with $capabilities and $limit action slots',
    Effect.fnUntraced(function* ({ capabilities, limit, markdown, inputActions, selected, lost, text, quote, files }) {
        const descriptor = yield* Chat.Chat.use((chat) => chat.descriptor('test')).pipe(Effect.provide(ChatTest.layer({ capabilities, limits: limit === undefined ? {} : { actionsPerMessage: limit } })));
        assert.deepStrictEqual(Agent.degradeContent(descriptor, { markdown, replyTo: { messageId: 'old' }, files: [report], actions: inputActions }), { markdown: text, replyTo: quote, files, actions: [...selected], degraded: [...lost] });
    }),
);

it.effect.prop(
    'keeps the first buttons that fit the action slots and lists the rest by label',
    { labels: Schema.Array(Schema.Literals(['Save', 'Share', 'Archive'])).check(Schema.isMaxLength(12)), limit: Schema.Int.check(Schema.isBetween({ minimum: 0, maximum: 12 })) },
    Effect.fnUntraced(function* ({ labels, limit }) {
        const descriptor = yield* Chat.Chat.use((chat) => chat.descriptor('test')).pipe(Effect.provide(ChatTest.layer({ capabilities: ['buttons'], limits: { actionsPerMessage: limit } })));
        const buttons = labels.map((label, index) => ({ _tag: 'Button', id: `id-${index}`, label }) as const);
        const { actions: retained, degraded, markdown } = Agent.degradeContent(descriptor, { markdown: 'Choose', actions: buttons });
        assert.deepStrictEqual(retained, buttons.slice(0, limit));
        assert.deepStrictEqual(degraded, labels.length > limit ? ['buttons'] : []);
        assert.deepStrictEqual(
            markdown.split('\n').filter((line) => line.startsWith('- ')),
            labels.slice(limit).map((label) => `- ${label}`),
        );
    }),
);

layer(ChatTest.layer(), { buildPerTest: true })('Agent with full capabilities', (methods) => {
    methods.effect(
        'limits backward history to recent messages, restores chronological order, and prepends the excluded opener',
        Effect.fnUntraced(function* () {
            const fake = yield* ChatTest.ChatTest;
            const chat = yield* Chat.Chat;
            const thread = yield* fake.makeThread('thread');
            const opener = Option.getOrThrow(yield* chat.opener(thread));
            yield* fake.userPosts(thread, { authorId: 'alice', text: 'old' });
            yield* chat.post(thread, { markdown: 'answer' });
            yield* fake.userPosts(thread, { authorId: 'bob', text: 'new' });
            const hydrated = yield* Agent.hydratePrompt(thread, { system: 'Be concise', maxMessages: 2 });
            assert.strictEqual(hydrated.source, 'history');
            assert.deepStrictEqual(hydrated.messages[0], opener);
            assert.deepStrictEqual(
                hydrated.messages.map(({ text }) => text),
                [opener.text, 'answer', 'new'],
            );
            assert.deepStrictEqual(hydrated.prompt.content, [
                Prompt.systemMessage({ content: 'Be concise' }),
                Prompt.userMessage({ content: [Prompt.textPart({ text: `[${opener.author.name ?? opener.author.id}]: ${opener.text}` })] }),
                Prompt.assistantMessage({ content: [Prompt.textPart({ text: 'answer' })] }),
                Prompt.userMessage({ content: [Prompt.textPart({ text: '[bob]: new' })] }),
            ]);
        }),
    );

    methods.effect(
        'lists the opener once when history already holds it',
        Effect.fnUntraced(function* () {
            const fake = yield* ChatTest.ChatTest;
            const chat = yield* Chat.Chat;
            const thread = yield* fake.makeThread('thread');
            const opener = Option.getOrThrow(yield* chat.opener(thread));
            assert.deepStrictEqual((yield* Agent.hydratePrompt(thread)).messages, [opener]);
        }),
    );

    methods.effect(
        'leaves the opener out when includeOpener is false',
        Effect.fnUntraced(function* () {
            const fake = yield* ChatTest.ChatTest;
            const thread = yield* fake.makeThread('thread');
            yield* fake.userPosts(thread, { authorId: 'alice', text: 'first' });
            yield* fake.userPosts(thread, { authorId: 'bob', text: 'second' });
            const { messages } = yield* Agent.hydratePrompt(thread, { maxMessages: 1, includeOpener: false });
            assert.deepStrictEqual(
                messages.map(({ text }) => text),
                ['second'],
            );
        }),
    );

    methods.effect(
        'spends one file budget across messages on accepted attachments alone and keeps text before files',
        Effect.fnUntraced(function* () {
            const fake = yield* ChatTest.ChatTest;
            const thread = yield* fake.makeThread();
            yield* fake.userPosts(thread, { text: 'first', files: [{ ...report, name: 'ignored.bin' }, { ...report, name: 'large.txt', content: new Uint8Array([1, 2, 3]) }, report] });
            yield* fake.userPosts(thread, { text: 'second', files: [{ ...report, name: 'extra.txt' }] });
            const hydrated = yield* Agent.hydratePrompt(thread, { attachments: { maxBytes: 2, maxFiles: 1, accept: ({ name }) => name?.endsWith('.txt') === true }, formatUserMessage: ({ text }) => text });
            assert.deepStrictEqual(
                hydrated.skippedAttachments.map(({ attachment, reason }) => [attachment.name, reason._tag]),
                [
                    ['ignored.bin', 'Filtered'],
                    ['large.txt', 'TooLarge'],
                    ['extra.txt', 'OverLimit'],
                ],
            );
            assert.deepStrictEqual(hydrated.prompt.content, [Prompt.userMessage({ content: [Prompt.textPart({ text: 'first' }), Prompt.filePart({ mediaType: 'text/plain', fileName: 'report.txt', data: new Uint8Array([65, 66]) })] }), Prompt.userMessage({ content: [Prompt.textPart({ text: 'second' })] })]);
        }),
    );

    methods.effect(
        'drops blank text only from a message that carries a file',
        Effect.fnUntraced(function* () {
            const fake = yield* ChatTest.ChatTest;
            const thread = yield* fake.makeThread();
            yield* fake.userPosts(thread, { text: '', files: [report] });
            yield* fake.userPosts(thread, { text: '' });
            const hydrated = yield* Agent.hydratePrompt(thread, { attachments: { maxBytes: 2 }, formatUserMessage: ({ text }) => text });
            assert.deepStrictEqual(hydrated.prompt.content, [Prompt.userMessage({ content: [Prompt.filePart({ mediaType: 'text/plain', fileName: 'report.txt', data: new Uint8Array([65, 66]) })] }), Prompt.userMessage({ content: [Prompt.textPart({ text: '' })] })]);
        }),
    );

    methods.effect(
        'retains text when an attachment download fails and returns the underlying ChatError',
        Effect.fnUntraced(function* () {
            const fake = yield* ChatTest.ChatTest;
            const thread = yield* fake.makeThread();
            yield* fake.userPosts(thread, { text: 'keep', files: [report] });
            const expectedReason = new ChatError.NotFound({ detail: 'attachment_not_found' });
            yield* fake.failNext('download', expectedReason);
            const hydrated = yield* Agent.hydratePrompt(thread, { attachments: { maxBytes: 2 } });
            assert.deepStrictEqual(
                hydrated.skippedAttachments.map(({ attachment, reason }) => ({ name: attachment.name, tag: reason._tag, cause: reason._tag === 'Failed' ? reason.error.reason : undefined })),
                [{ name: 'report.txt', tag: 'Failed', cause: expectedReason }],
            );
            assert.deepStrictEqual(hydrated.prompt.content, [Prompt.userMessage({ content: [Prompt.textPart({ text: '[user]: keep' })] })]);
        }),
    );

    methods.effect.each([
        { button: 'tool_approve', approved: true },
        { button: 'tool_reject', approved: false },
    ])(
        'decodes $button clicks into a decision bound to its user, message and thread',
        Effect.fnUntraced(function* ({ button, approved }) {
            const fake = yield* ChatTest.ChatTest;
            const thread = yield* fake.makeThread();
            const result = yield* Agent.Approval.postRequest(thread, { approvalId: 'approval-9', toolCallId: 'call-5' });
            const decisions = yield* Ref.make<readonly (typeof Agent.Approval.Decision.Type)[]>([]);
            const { layer: approvalLayer } = Agent.Approval.group((decision) => Ref.update(decisions, Array.append(decision)).pipe(Effect.as(ChatInteraction.ack)));
            const click = yield* fake.click(result.messageId, button, { userId: 'reviewer' });
            yield* fake.interact(click).pipe(Effect.provide(approvalLayer.pipe(Layer.provideMerge(ChatInteraction.layer()))));
            const recorded = yield* Ref.get(decisions);
            assert.deepStrictEqual(recorded, [{ approvalId: 'approval-9', approved, userId: 'reviewer', thread, messageId: result.messageId }]);
            const [decision] = recorded;
            assertDefined(decision);
            assert.deepStrictEqual(Agent.Approval.toPromptMessage(decision), Prompt.toolMessage({ content: [Prompt.toolApprovalResponsePart({ approvalId: 'approval-9', approved })] }));
        }),
    );

    methods.effect(
        'names the tool, its call and its summary in an approval request',
        Effect.fnUntraced(function* () {
            const fake = yield* ChatTest.ChatTest;
            const thread = yield* fake.makeThread();
            yield* Agent.Approval.postRequest(thread, { approvalId: 'approval-9', toolCallId: 'call-5', toolName: 'review', summary: 'Check the document' });
            assert.deepStrictEqual(
                (yield* fake.messages(thread)).map(({ text }) => text),
                ['Tool `review` (`call-5`) requires approval.\n\nCheck the document'],
            );
        }),
    );

    methods.effect(
        'edits an existing message when available instead of creating a new approval message',
        Effect.fnUntraced(function* () {
            const fake = yield* ChatTest.ChatTest;
            const chat = yield* Chat.Chat;
            const thread = yield* fake.makeThread();
            const original = yield* chat.post(thread, { markdown: 'working' });
            const result = yield* Agent.Approval.postRequest(thread, { approvalId: 'a', toolCallId: 'call', edit: { messageId: original.id, markdownPrefix: 'working' } });
            assert.deepStrictEqual(result, { messageId: original.id, degraded: [] });
            assert.deepStrictEqual(
                (yield* fake.messages(thread)).map(({ id, text }) => [id, text]),
                [[original.id, 'working\n\nTool call `call` requires approval.']],
            );
        }),
    );
});

layer(ChatTest.layer({ capabilities: [] }), { buildPerTest: true })('Agent without optional capabilities', (methods) => {
    methods.effect(
        'uses fallback history and records unsupported downloads without attempting network work',
        Effect.fnUntraced(function* () {
            const fake = yield* ChatTest.ChatTest;
            const thread = yield* fake.makeThread();
            yield* fake.userPosts(thread, { authorId: 'ada', text: 'document', files: [report] });
            const messages = yield* fake.messages(thread);
            const hydrated = yield* Agent.hydratePrompt(thread, { fallbackMessages: messages, attachments: { maxBytes: 2 } });
            assert.strictEqual(hydrated.source, 'fallback');
            assert.deepStrictEqual(hydrated.messages, messages);
            assert.deepStrictEqual(
                hydrated.skippedAttachments.map(({ attachment, reason }) => [attachment.name, reason._tag]),
                [['report.txt', 'Unsupported']],
            );
            assert.deepStrictEqual(
                (yield* fake.calls).filter(({ op }) => op === 'download'),
                [],
            );
            assert.deepStrictEqual(hydrated.prompt.content, [Prompt.userMessage({ content: [Prompt.textPart({ text: '[ada]: document' })] })]);
        }),
    );

    methods.effect(
        'posts readable approval alternatives on a platform without editing or buttons',
        Effect.fnUntraced(function* () {
            const fake = yield* ChatTest.ChatTest;
            const thread = yield* fake.makeThread();
            const result = yield* Agent.Approval.postRequest(thread, { approvalId: 'a', toolCallId: 'call', labels: { approve: 'Allow', reject: 'Refuse' }, edit: { messageId: 'missing' } });
            assert.deepStrictEqual(result.degraded, ['buttons']);
            assert.deepStrictEqual(
                (yield* fake.messages(thread)).map(({ text }) => text),
                ['Tool call `call` requires approval.\n\n- Allow\n- Refuse'],
            );
        }),
    );

    methods.effect(
        'streams only text to the conversation while preserving approval requests and the final finish reason',
        Effect.fnUntraced(function* () {
            const fake = yield* ChatTest.ChatTest;
            const thread = yield* fake.makeThread();
            const approval = Response.toolApprovalRequestPart({ approvalId: 'a1', toolCallId: 't9' });
            const call = Response.makePart('tool-call', { id: 't9', name: 'review', params: { document: '9' }, providerExecuted: false });
            const parts = Stream.make(
                Response.makePart('text-delta', { id: 't', delta: 'First ' }),
                call,
                approval,
                Response.makePart('text-delta', { id: 't', delta: 'second' }),
                Response.makePart('finish', { reason: 'tool-calls', usage: new Response.Usage({ inputTokens: {}, outputTokens: {} }) }),
                Response.makePart('finish', { reason: 'stop', usage: new Response.Usage({ inputTokens: {}, outputTokens: {} }) }),
            );
            const streamed = yield* Agent.streamReply(thread, parts);
            assert.deepStrictEqual(
                (yield* fake.messages(thread)).map(({ text }) => text),
                ['First second'],
            );
            assert.deepStrictEqual(streamed.approvalRequests, [approval]);
            assert.deepStrictEqual(streamed.toolCalls, [call]);
            assertSome(streamed.finishReason, 'stop');
        }),
    );

    methods.effect(
        'stops an in-flight reply at the stop signal, retaining only the text already streamed',
        Effect.fnUntraced(function* () {
            const fake = yield* ChatTest.ChatTest;
            const thread = yield* fake.makeThread();
            const entered = yield* Deferred.make<undefined>();
            const stop = yield* Deferred.make<void>();
            const parts = Stream.make(Response.makePart('text-delta', { id: 't', delta: 'Partial draft' })).pipe(Stream.concat(entered.pipe(Deferred.succeed(undefined), Effect.andThen(Effect.never), Stream.fromEffect)));
            const reply = yield* Agent.streamReply(thread, parts, { stopSignal: Deferred.await(stop) }).pipe(Effect.forkChild);
            yield* Deferred.await(entered);
            yield* Deferred.succeed(stop, undefined);
            const completed = yield* Fiber.join(reply);
            assert.deepStrictEqual(
                (yield* fake.messages(thread)).map(({ text }) => text),
                ['Partial draft'],
            );
            assert.deepStrictEqual([completed.finishReason, completed.toolCalls, completed.approvalRequests], [Option.none(), [], []]);
        }),
    );
});
