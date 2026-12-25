import { CodeBlock } from '@rasm/web-ui/code/block';
import { Transcript } from '@rasm/web-ui/conversation/transcript';
import { LocaleProvider } from '@rasm/web-ui/localization';
import { Array, type Record, Schema } from 'effect';
import { Prompt, Response, Tool, Toolkit } from 'effect/ai';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';
import { codeLayer } from '#/code/grammars';

// --- [FIXTURES] ------------------------------------------------------------------------

const RunTests = Tool.make('RunTests', { parameters: Schema.Struct({ project: Schema.String }), success: Schema.Struct({ output: Schema.String }) }).annotate(Tool.Destructive, false);

const RemoveFiles = Tool.make('RemoveFiles', { parameters: Tool.EmptyParams }).annotate(Tool.Title, 'Remove files');

const Tools = Toolkit.make(RunTests, RemoveFiles);

const Message = UiSchema.TaggedEnum({ Asked: {}, Arrived: {}, Ended: {}, Older: {}, Moved: { messageIndex: Schema.Finite, offset: Schema.Finite, unreadCount: Schema.Finite }, Answered: { approvalId: Schema.String, approved: Schema.Boolean, remember: Schema.Boolean, reason: Schema.optionalKey(Schema.String) } });

const Props = Schema.Struct({
    messages: Schema.Array(Prompt.Message),
    from: Schema.Int,
    blockSize: Schema.optionalKey(Schema.Int),
    arriving: Schema.optionalKey(Schema.Array(Schema.Literals(['thought', 'step', 'text']))),
    initialPosition: Schema.optionalKey(Schema.Struct({ messageIndex: Schema.Int, offset: Schema.Finite })),
});

const paragraph = (words: string) => `${words} `.repeat(24);

const exchange = (index: number): readonly Prompt.Message[] => [Prompt.userMessage({ content: [Prompt.textPart({ text: `Question ${index}` })] }), Prompt.assistantMessage({ content: [Prompt.textPart({ text: paragraph(`Answer ${index}`) })] })];

const pieces: Record.ReadonlyRecord<'thought' | 'step' | 'text', readonly Response.StreamPart<typeof Tools.tools>[]> = {
    thought: [Response.makePart('reasoning-start', { id: 'r' }), Response.makePart('reasoning-delta', { id: 'r', delta: 'Weighing it' })],
    step: [Response.makePart('reasoning-end', { id: 'r' }), Response.makePart('tool-params-start', { id: 'c', name: 'RunTests', providerExecuted: false })],
    text: [Response.makePart('text-start', { id: 't' }), Response.makePart('text-delta', { id: 't', delta: 'It **works**' })],
};

const laterParts = Array.makeBy(9, (index) => [Response.makePart('text-start', { id: `${index}` }), Response.makePart('text-delta', { id: `${index}`, delta: paragraph(`Part ${index}`) })]);

const Page = Html.component({
    name: 'ConversationPage',
    props: Props,
    model: Schema.Struct({ from: Schema.Int, messages: Schema.Array(Prompt.Message), steps: Schema.NullOr(Schema.Int), answer: Schema.String, place: Schema.String }),
    message: Message,
    reads: { locale: { provider: LocaleProvider, optional: true } },
}).make({
    init: ({ props: { messages, from, arriving } }) => ({ from, messages, steps: arriving === undefined ? null : 0, answer: '', place: '' }),
    update: {
        Asked: ($) => $.evolve({ messages: [...$.model.messages, Prompt.userMessage({ content: [Prompt.textPart({ text: 'Newest question' })] })], steps: 0 }),
        Arrived: ($) => $.evolve({ steps: ($.model.steps ?? 0) + 1 }),
        Ended: ($) => $.evolve({ messages: [...$.model.messages, Prompt.assistantMessage({ content: [Prompt.textPart({ text: paragraph('Newest answer') })] })], steps: null }),
        Older: ($) => $.evolve({ from: Math.max(0, $.model.from - 10), messages: [...Array.makeBy(5, (index) => exchange(($.model.from - 10) / 2 + index)).flat(), ...$.model.messages] }),
        Moved: ($, { messageIndex, offset, unreadCount }) => $.evolve({ place: `${messageIndex} ${Math.round(offset)} ${unreadCount}` }),
        Answered: ($, answer) => $.evolve({ answer: [answer.approvalId, `${answer.approved}`, `${answer.remember}`, answer.reason ?? ''].join(' ') }),
    },
    view: (h, { from, messages, steps, answer, place }) =>
        h.div
            .style({ display: 'grid', gridTemplateRows: `${h.props.blockSize ?? 400}px auto`, inlineSize: '600px' })
            .children(
                Transcript(h, {
                    label: 'Conversation',
                    firstMessageIndex: from,
                    messages,
                    streamParts: steps === null ? null : [...(h.props.arriving ?? []).flatMap((piece) => pieces[piece]), ...laterParts.slice(0, steps).flat()],
                    toolkit: Tools,
                    tools: { RunTests: ({ project }, result) => ({ running: `Testing ${project}`, done: `Tested ${project}`, failed: `${project} has failures`, children: () => h.pre.style({ blockSize: '900px' }).children(result?.output ?? '') }) },
                    describeMessage: (message) =>
                        message.role === 'user' ? { delivery: { error: 'Not sent', onRetry: Message.Asked() } } : { sources: [Response.UrlSourcePart.make({ id: 's', url: new URL('https://example.com/a'), title: 'Field notes', metadata: {}, '~effect/ai/Response/Part': '~effect/ai/Response/Part' })] },
                    ...(h.props.initialPosition !== undefined && { initialPosition: h.props.initialPosition }),
                    onLoadPrevious: Message.Older(),
                    onPositionChange: Message.Moved,
                    onApprovalResponse: ({ approvalId, approved, remember, reason }) => Message.Answered({ approvalId, approved, remember, ...(reason !== undefined && { reason }) }),
                }),
                h.div.children(h.button.on('click', Message.Asked()).children('Ask'), h.button.on('click', Message.Arrived()).children('Arrive'), h.button.on('click', Message.Ended()).children('End'), h.output.attr('aria-label', 'Answer').children(answer), h.output.attr('aria-label', 'Place').children(place)),
            ),
});

const Persian = Html.component({ name: 'PersianConversation', props: Props, model: Schema.Null, message: Schema.Never }).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) => LocaleProvider(h, { props: { locale: new Intl.Locale('fa') }, view: ({ lang, dir }) => h.div.attrs({ lang, dir }).children(Page(h, { props: h.props })) }),
});

const ReviewMessage = UiSchema.TaggedEnum({ Retried: {}, VersionSelected: { version: Schema.Int }, PreviousRequested: {} });

const Review = Html.component({
    name: 'ReviewedConversation',
    props: Schema.Struct({ messages: Schema.Array(Prompt.Message), firstMessageIndex: Schema.Int }),
    model: Schema.Struct({ version: Schema.Int, isSending: Schema.Boolean, requestCount: Schema.Int }),
    message: ReviewMessage,
    reads: { locale: { provider: LocaleProvider, optional: true } },
}).make({
    init: () => ({ version: 1, isSending: false, requestCount: 0 }),
    update: { Retried: ($) => $.evolve({ isSending: true }), VersionSelected: ($, { version }) => $.evolve({ version }), PreviousRequested: ($) => $.evolve({ requestCount: $.model.requestCount + 1 }) },
    view: (h, { version, isSending, requestCount }) =>
        h.div
            .style({ display: 'grid', gridTemplateRows: '400px auto', inlineSize: '600px' })
            .children(
                Transcript(h, {
                    ...h.props,
                    label: 'Conversation',
                    describeMessage: ({ role }) => (role === 'user' ? { delivery: isSending ? 'sending' : { error: 'Not sent', onRetry: ReviewMessage.Retried() } } : { versions: { index: version, count: 3, onSelect: (index) => ReviewMessage.VersionSelected({ version: index }) } }),
                    renderCodeBlock: (codeBlock) => CodeBlock(h, codeBlock),
                    onLoadPrevious: ReviewMessage.PreviousRequested(),
                }),
                h.output.attr('aria-label', 'Requests').children(`${requestCount}`),
            ),
});

const call = (id: string, name: string, params: unknown) => Prompt.toolCallPart({ id, name, params, providerExecuted: false });

const asks = [
    Prompt.userMessage({ content: [Prompt.textPart({ text: 'Clean up' })] }),
    Prompt.assistantMessage({ content: [call('a', 'RunTests', { project: 'web-ui' }), Prompt.toolApprovalRequestPart({ approvalId: 'first', toolCallId: 'a' }), call('b', 'RemoveFiles', {}), Prompt.toolApprovalRequestPart({ approvalId: 'second', toolCallId: 'b' })] }),
];

const thread = Array.makeBy(20, (index) => exchange(index + 10)).flat();

// --- [COMPOSITION] ---------------------------------------------------------------------

const TranscriptCases = {
    ...Case.make(Page, {
        long: { props: Props.make({ messages: thread, from: 0 }) },
        older: { props: Props.make({ messages: thread, from: 20 }) },
        resumed: { props: Props.make({ messages: thread, from: 0, initialPosition: { messageIndex: 8, offset: 30 } }) },
        steps: {
            props: Props.make({
                messages: [
                    Prompt.userMessage({ content: [Prompt.textPart({ text: 'Ask ' }), Prompt.textPart({ text: '@Ada', options: { mention: { trigger: '@', id: 'ada' } } }), Prompt.textPart({ text: ' to test it' })] }),
                    Prompt.assistantMessage({ content: [Prompt.reasoningPart({ text: 'First the suites' }), call('a', 'RunTests', { project: 'web-ui' }), call('b', 'RunTests', { project: 'web-motion' }), call('c', 'RemoveFiles', {})] }),
                    Prompt.toolMessage({ content: [Prompt.toolResultPart({ id: 'a', name: 'RunTests', isFailure: false, result: { output: 'ok' }, providerExecuted: false }), Prompt.toolResultPart({ id: 'b', name: 'RunTests', isFailure: true, result: 'no', providerExecuted: false })] }),
                ],
                from: 0,
            }),
        },
        asks: { props: Props.make({ messages: asks, from: 0, blockSize: 640 }) },
        arriving: { props: Props.make({ messages: [Prompt.userMessage({ content: [Prompt.textPart({ text: 'Does it work?' })] })], from: 0, arriving: ['thought'] }) },
        writing: { props: Props.make({ messages: [Prompt.userMessage({ content: [Prompt.textPart({ text: 'Does it work?' })] })], from: 0, arriving: ['thought', 'step', 'text'] }) },
    }),
    ...Case.make(Review, {
        unloaded: { props: { messages: thread, firstMessageIndex: 20 }, layer: codeLayer },
        mixed: {
            props: { messages: [Prompt.userMessage({ content: [Prompt.textPart({ text: 'How do I add it up?' })] }), Prompt.assistantMessage({ content: [call('a', 'constructor', {}), Prompt.textPart({ text: 'این‌طور جمع می‌شود:\n\n```typescript title="sum.ts"\nconst total = 1;\n```' })] })], firstMessageIndex: 0 },
            layer: codeLayer,
        },
    }),
    ...Case.make(Persian, { persian: { props: Props.make({ messages: asks, from: 0 }) } }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { TranscriptCases };
