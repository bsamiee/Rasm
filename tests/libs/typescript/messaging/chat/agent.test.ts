import { assert, it } from '@effect/vitest';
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
    { capabilities: ['buttons', 'selects', 'replyTo', 'files'] as const, limit: 3, selected: actions, lost: [], text: 'Summary', quote: { messageId: 'old' }, files: [report] },
    { capabilities: ['buttons'] as const, limit: 1, selected: [actions[1]], lost: ['replyTo', 'files', 'selects', 'buttons'] as const, text: 'Summary\n\nAttachments unavailable on test: report.txt\n- Color: Red, Blue\n- Save', quote: undefined, files: [] },
    { capabilities: ['buttons', 'selects'] as const, limit: 0, selected: [], lost: ['replyTo', 'files', 'selects', 'buttons'] as const, text: 'Summary\n\nAttachments unavailable on test: report.txt\n- Color: Red, Blue\n- [Guide](https://guide.example)\n- Save', quote: undefined, files: [] },
])(
    'preserves supported content with $capabilities and $limit action slots',
    Effect.fnUntraced(function* ({ capabilities, limit, selected, lost, text, quote, files }) {
        const descriptor = yield* Chat.Chat.use((chat) => chat.descriptor('test')).pipe(Effect.provide(ChatTest.layer({ capabilities, limits: { actionsPerMessage: limit } })));
        assert.deepStrictEqual(Agent.degradeContent(descriptor, { markdown: 'Summary', replyTo: { messageId: 'old' }, files: [report], actions }), {
            markdown: text,
            replyTo: quote,
            files,
            actions: [...selected],
            degraded: [...lost],
        });
    }),
);

it.effect.prop(
    'allocates available action slots in order for arbitrary button counts and slot budgets',
    { count: Schema.Int.check(Schema.isBetween({ minimum: 0, maximum: 12 })), limit: Schema.Int.check(Schema.isBetween({ minimum: 0, maximum: 12 })) },
    Effect.fnUntraced(function* ({ count, limit }) {
        const descriptor = yield* Chat.Chat.use((chat) => chat.descriptor('test')).pipe(Effect.provide(ChatTest.layer({ capabilities: ['buttons'], limits: { actionsPerMessage: limit } })));
        const buttons = Array.makeBy(count, (index) => ({ _tag: 'Button', id: `id-${index}`, label: `Choice ${index}` }) as const);
        const { actions: retained, degraded, markdown } = Agent.degradeContent(descriptor, { markdown: 'Choose', actions: buttons });
        assert.deepStrictEqual(retained, buttons.slice(0, limit));
        assert.deepStrictEqual(degraded, count > limit ? ['buttons'] : []);
        assert.deepStrictEqual(
            markdown.split('\n').filter((line) => line.startsWith('- ')),
            buttons.slice(limit).map(({ label }) => `- ${label}`),
        );
    }),
    { arbitrary: { seed: 2026, runs: 60 } },
);

it.effect(
    'limits backward history to recent messages, restores chronological order, and prepends the excluded opener',
    Effect.fnUntraced(function* () {
        const fake = yield* ChatTest.ChatTest;
        const chat = yield* Chat.Chat;
        const thread = yield* fake.makeThread('thread');
        const opener = yield* chat.opener(thread);
        assert.isTrue(Option.isSome(opener));
        yield* fake.userPosts(thread, { authorId: 'alice', text: 'old' });
        yield* chat.post(thread, { markdown: 'answer' });
        yield* fake.userPosts(thread, { authorId: 'bob', text: 'new' });
        const hydrated = yield* Agent.hydratePrompt(thread, { system: 'Be concise', maxMessages: 2 });
        assert.strictEqual(hydrated.source, 'history');
        assert.deepStrictEqual(
            hydrated.messages.map(({ id, text }) => ({ id, text })).slice(0, 1),
            Array.fromOption(opener).map(({ id, text }) => ({ id, text })),
        );
        assert.deepStrictEqual(
            hydrated.messages.slice(1).map(({ text }) => text),
            ['answer', 'new'],
        );
        assert.deepStrictEqual(
            hydrated.prompt.content.slice(1).map(({ role }) => role),
            ['user', 'assistant', 'user'],
        );
        assert.deepInclude(hydrated.prompt.content[0], { role: 'system', content: 'Be concise' });
    }, Effect.provide(ChatTest.layer())),
);

it.effect(
    'does not duplicate the opener when history already contains it',
    Effect.fnUntraced(function* () {
        const fake = yield* ChatTest.ChatTest;
        const chat = yield* Chat.Chat;
        const thread = yield* fake.makeThread('thread');
        const opener = Option.getOrThrow(yield* chat.opener(thread));
        assert.deepStrictEqual((yield* Agent.hydratePrompt(thread)).messages, [opener]);
    }, Effect.provide(ChatTest.layer())),
);

it.effect(
    'uses fallback history and records unsupported downloads without attempting network work',
    Effect.fnUntraced(
        function* () {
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
        },
        Effect.provide(ChatTest.layer({ capabilities: [] })),
    ),
);

it.effect(
    'applies a shared accepted-file budget, skips filtered and oversized attachments without spending it',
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
        assert.deepStrictEqual(
            hydrated.prompt.content.map(({ content }) => content),
            [[Prompt.textPart({ text: 'first' }), Prompt.filePart({ mediaType: 'text/plain', fileName: 'report.txt', data: new Uint8Array([65, 66]) })], [Prompt.textPart({ text: 'second' })]],
        );
    }, Effect.provide(ChatTest.layer())),
);

it.effect(
    'retains text when an attachment download fails and returns the typed failure',
    Effect.fnUntraced(function* () {
        const fake = yield* ChatTest.ChatTest;
        const thread = yield* fake.makeThread();
        yield* fake.userPosts(thread, { text: 'keep', files: [report] });
        yield* fake.failNext('download', new ChatError.NotFound({ detail: 'attachment_not_found' }));
        const hydrated = yield* Agent.hydratePrompt(thread, { attachments: { maxBytes: 2 } });
        assert.deepStrictEqual(
            hydrated.skippedAttachments.map(({ attachment, reason }) => ({ name: attachment.name, reason: reason._tag })),
            [{ name: 'report.txt', reason: 'Failed' }],
        );
        assert.deepInclude(hydrated.prompt.content[0], { role: 'user' });
        assert.deepStrictEqual(hydrated.prompt.content[0]?.content, [Prompt.textPart({ text: '[user]: keep' })]);
    }, Effect.provide(ChatTest.layer())),
);

it.effect.each([
    { button: 'tool_approve', approved: true },
    { button: 'tool_reject', approved: false },
])(
    'decodes $button clicks into a decision bound to its user, message and thread',
    Effect.fnUntraced(function* ({ button, approved }) {
        const fake = yield* ChatTest.ChatTest;
        const thread = yield* fake.makeThread();
        const result = yield* Agent.Approval.postRequest(thread, { approvalId: 'approval-9', toolCallId: 'call-5', toolName: 'review', summary: 'Check the document' });
        const decisions = yield* Ref.make<readonly (typeof Agent.Approval.Decision.Type)[]>([]);
        const { layer } = Agent.Approval.group((decision) => Ref.update(decisions, Array.append(decision)).pipe(Effect.as(ChatInteraction.ack)));
        const click = yield* fake.click(result.messageId, button, { userId: 'reviewer' });
        yield* fake.interact(click).pipe(Effect.provide(layer.pipe(Layer.provideMerge(ChatInteraction.layer()))));
        assert.deepStrictEqual(yield* Ref.get(decisions), [{ approvalId: 'approval-9', approved, userId: 'reviewer', thread, messageId: result.messageId }]);
        const [decision] = yield* Ref.get(decisions);
        assert.isDefined(decision);
        assert.deepStrictEqual(Agent.Approval.toPromptMessage(decision).content, [Prompt.toolApprovalResponsePart({ approvalId: 'approval-9', approved })]);
    }, Effect.provide(ChatTest.layer())),
);

it.effect(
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
    }, Effect.provide(ChatTest.layer())),
);

it.effect(
    'posts readable approval alternatives on a platform without editing or buttons',
    Effect.fnUntraced(
        function* () {
            const fake = yield* ChatTest.ChatTest;
            const thread = yield* fake.makeThread();
            const result = yield* Agent.Approval.postRequest(thread, { approvalId: 'a', toolCallId: 'call', labels: { approve: 'Allow', reject: 'Refuse' }, edit: { messageId: 'missing' } });
            assert.deepStrictEqual(result.degraded, ['buttons']);
            assert.deepStrictEqual(
                (yield* fake.messages(thread)).map(({ text }) => text),
                ['Tool call `call` requires approval.\n\n- Allow\n- Refuse'],
            );
        },
        Effect.provide(ChatTest.layer({ capabilities: [] })),
    ),
);

it.effect(
    'streams only text to the conversation while preserving approval requests and the final finish reason',
    Effect.fnUntraced(
        function* () {
            const fake = yield* ChatTest.ChatTest;
            const thread = yield* fake.makeThread();
            const approval = Response.toolApprovalRequestPart({ approvalId: 'a1', toolCallId: 't9' });
            const call = Response.makePart('tool-call', { id: 't9', name: 'review', params: { document: '9' }, providerExecuted: false });
            const parts = Stream.make(Response.makePart('text-delta', { id: 't', delta: 'First ' }), call, approval, Response.makePart('text-delta', { id: 't', delta: 'second' }), Response.makePart('finish', { reason: 'stop', usage: new Response.Usage({ inputTokens: {}, outputTokens: {} }) }));
            const streamed = yield* Agent.streamReply(thread, parts);
            assert.deepStrictEqual(
                (yield* fake.messages(thread)).map(({ text }) => text),
                ['First second'],
            );
            assert.deepStrictEqual(streamed.approvalRequests, [approval]);
            assert.deepStrictEqual(streamed.toolCalls, [call]);
            assert.deepStrictEqual(streamed.finishReason, Option.some('stop'));
        },
        Effect.provide(ChatTest.layer({ capabilities: [] })),
    ),
);

it.effect(
    'stops an in-flight reply at the stop signal, retaining only the text already streamed',
    Effect.fnUntraced(
        function* () {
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
        },
        Effect.provide(ChatTest.layer({ capabilities: [] })),
    ),
);
