import type { Format } from '@rasm/intl/format';
import { translate } from '@rasm/intl/translate';
import { Presence } from '@rasm/web-motion/presence';
import { Array, Context, type DateTime, Function, Iterable, Match, Option, Predicate, Record, Schema, Struct } from 'effect';
import { Prompt, Response, Tool, type Toolkit } from 'effect/ai';
import { Base64 } from 'effect/encoding';
import { Component, Renderer, UiSchema, type View } from 'effect/ui';
import { Html, HtmlCommand, Markdown, MarkdownParser } from 'effect/ui/html';
import { VirtualList, VirtualListScrollTarget } from 'effect/ui/kit';
import { ChevronLeft, ChevronRight } from 'lucide';
import { DisplayAvatar } from '#/display/avatar';
import { Icon } from '#/display/icon';
import { Prose } from '#/display/prose';
import { Localized } from '#/localized';
import { lowerBound } from '#/lower-bound';
import { Part } from '#/part';

// --- [TYPES] ---------------------------------------------------------------------------

const ScrollPosition = Schema.Struct({ messageIndex: Schema.Int, offset: Schema.Finite, unreadCount: Schema.Int });

const InitialPosition = Schema.Union([Schema.Literals(['end', 'last-question']), ScrollPosition.mapFields(Struct.omit(['unreadCount']))]);

const ApprovalResponse = Schema.Struct({ approvalId: Schema.String, approved: Schema.Boolean, reason: Schema.optionalKey(Schema.String), remember: Schema.Boolean });

const Message = UiSchema.TaggedEnum({
    MessagesChanged: { hasNewTurn: Schema.Boolean, isComplete: Schema.Boolean },
    Scrolled: { first: Schema.Finite, last: Schema.Finite, firstOffset: Schema.Finite, atEnd: Schema.Boolean, scrolling: Schema.Boolean },
    StartRendered: {},
    ContentPressed: {},
    EndRequested: {},
    RememberChanged: { approvalId: Schema.String, remember: Schema.Boolean },
    ReasonChanged: { approvalId: Schema.String, reason: Schema.String },
    ApprovalSubmitted: Struct.pick(ApprovalResponse.fields, ['approvalId', 'approved']),
    RetryPressed: { messageIndex: Schema.Int },
});

const Events = UiSchema.TaggedEnum({ ApprovalSubmitted: ApprovalResponse.fields, PositionChanged: ScrollPosition.fields, StartReached: {}, RetryPressed: { messageIndex: Schema.Int } });

type ConversationMessage = Prompt.UserMessage | Prompt.AssistantMessage;

interface ToolLabels<Msg, R> {
    readonly children?: () => View.Input<Msg, R>;
    readonly running: string;
    readonly done: string;
    readonly failed?: string;
}

interface MessageDetails<Msg> {
    readonly author?: { readonly name: string; readonly src?: string };
    readonly createdAt?: DateTime.Utc;
    readonly delivery?: 'waiting' | 'sending' | 'sent' | 'read' | { readonly error: string; readonly onRetry: Msg };
    readonly sources?: readonly (Response.DocumentSourcePart | Response.UrlSourcePart)[];
    readonly versions?: { readonly index: number; readonly count: number; readonly onSelect: (index: number) => Msg };
}

interface TranscriptOptions<Msg, R, T extends Record.ReadonlyRecord<string, Tool.Any>> {
    readonly key?: string;
    readonly label: string;
    readonly messages: readonly Prompt.Message[];
    readonly firstMessageIndex?: number;
    readonly itemSize?: number;
    readonly streamParts?: readonly Response.StreamPart<T>[] | null;
    readonly toolkit?: Toolkit.Toolkit<T>;
    readonly tools?: { readonly [Name in keyof T]?: (params: Tool.ParametersEncoded<T[Name]>, result: Tool.SuccessEncoded<T[Name]> | undefined) => ToolLabels<Msg, R> };
    readonly describeMessage?: (message: ConversationMessage, index: number) => MessageDetails<Msg>;
    readonly actions?: (message: ConversationMessage, index: number) => View.Input<Msg, R>;
    readonly renderSeparator?: (previous: Prompt.Message | undefined, next: Prompt.Message) => View.Input<Msg, R>;
    readonly renderCodeBlock?: (codeBlock: { readonly code: string; readonly language?: string; readonly meta?: string; readonly streaming: boolean }) => View.Content<Msg, R>;
    readonly empty?: View.Input<Msg, R>;
    readonly initialPosition?: typeof InitialPosition.Type;
    readonly autoScroll?: boolean;
    readonly onPositionChange?: (position: typeof ScrollPosition.Type) => Msg;
    readonly onLoadPrevious?: Msg;
    readonly onApprovalResponse?: (response: typeof ApprovalResponse.Type) => Msg;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [MESSAGES]

const toMessages = (streamParts: readonly Response.AnyPart[]): readonly Prompt.Message[] => {
    const toolCallIds = new Set(streamParts.flatMap((part) => (part.type === 'tool-call' ? [part.id] : [])));
    const endParts = new Map(
        streamParts.flatMap((part): readonly (readonly [key: string, endPart: Response.AnyPart | undefined])[] =>
            Match.value(part).pipe(
                Match.discriminators('type')({
                    'text-start': ({ id }) => [[`text ${id}`, Response.makePart('text-end', { id })] as const],
                    'text-end': ({ id }) => [[`text ${id}`, undefined] as const],
                    'reasoning-start': ({ id }) => [[`reasoning ${id}`, Response.makePart('reasoning-end', { id })] as const],
                    'reasoning-end': ({ id }) => [[`reasoning ${id}`, undefined] as const],
                    'tool-params-start': ({ id, name }) => (toolCallIds.has(id) ? [] : [[`tool ${id}`, Response.makePart('tool-call', { id, name, params: undefined, providerExecuted: false })] as const]),
                }),
                Match.orElse(() => []),
            ),
        ),
    );
    return Prompt.fromResponseParts([...streamParts, ...endParts.values().flatMap((part) => Array.fromNullishOr(part))]).content;
};

const groupTurns = (messages: readonly Prompt.Message[], firstMessageIndex: number) => {
    const entries = messages.flatMap((message, offset) => (message.role === 'system' ? [] : [{ message, index: firstMessageIndex + offset }]));
    const turns = Iterable.groupWith(entries, (_, { message }) => message.role !== 'user');
    return Iterator.from(turns)
        .map((turn) => ({ key: `${turn[0].index}`, index: turn[0].index, question: turn[0].message, messages: turn }))
        .toArray();
};

const parseDocument = Function.memoize((part: Prompt.TextPart | Prompt.ReasoningPart) => MarkdownParser.parseMarkdownLenient(part.text).document);

const toFileUrl = ({ data, mediaType }: Prompt.FilePart): string =>
    Match.value(data).pipe(
        Match.when(Predicate.isString, (text) => (URL.canParse(text) ? text : `data:${mediaType};base64,${text}`)),
        Match.when(Predicate.isUint8Array, (bytes) => `data:${mediaType};base64,${Base64.encode(bytes)}`),
        Match.orElse(({ href }) => href),
    );

const countAfter = (indexes: readonly number[], index: number): number => indexes.length - lowerBound(indexes.length, (position) => (indexes[position] ?? index) <= index);

// --- [TEXTS]

const translations = translate(
    'en',
    {
        user: 'You',
        assistant: 'Assistant',
        reasoningActive: 'Thinking',
        reasoning: 'Thought',
        responding: 'Answering',
        responseComplete: 'Answer complete',
        scrollToEnd: 'Go to the end',
        unread: (count: number, format: Format) => format.count(count, { one: 'new message', other: 'new messages' }),
        running: (tool: string) => `Running ${tool}`,
        failed: (tool: string) => `${tool} failed`,
        stopped: (tool: string) => `${tool} stopped`,
        approvalQuestion: (tool: string) => `Allow ${tool}?`,
        approve: 'Allow',
        deny: 'Deny',
        approved: 'Allowed',
        denied: 'Denied',
        remember: 'Do not ask again for this',
        reason: 'Reason, if you deny',
        sources: (count: number, format: Format) => format.count(count, { one: 'source', other: 'sources' }),
        waiting: 'Waiting to send',
        sending: 'Sending',
        sent: 'Sent',
        read: 'Read',
        retry: 'Try again',
        previousVersion: 'Previous version',
        nextVersion: 'Next version',
        image: 'Attached picture',
        time: (createdAt: DateTime.Utc, format: Format) => format.date(createdAt, { hour: 'numeric', minute: '2-digit' }),
    },
    {
        ar: {
            user: 'أنت',
            assistant: 'المساعد',
            reasoningActive: 'يفكّر',
            reasoning: 'التفكير',
            responding: 'يكتب الإجابة',
            responseComplete: 'اكتملت الإجابة',
            scrollToEnd: 'إلى النهاية',
            unread: (count, format) => format.plural(count, { zero: 'لا رسائل جديدة', one: 'رسالة جديدة', two: 'رسالتان جديدتان', few: `${format.number(count)} رسائل جديدة`, many: `${format.number(count)} رسالة جديدة`, other: `${format.number(count)} رسالة جديدة` }),
            running: (tool) => `يجري تنفيذ ${tool}`,
            failed: (tool) => `تعذّر تنفيذ ${tool}`,
            stopped: (tool) => `توقّف ${tool}`,
            approvalQuestion: (tool) => `هل تسمح بتنفيذ ${tool}؟`,
            approve: 'سماح',
            deny: 'رفض',
            approved: 'سُمح به',
            denied: 'رُفض',
            remember: 'لا تسأل عن هذا مجددًا',
            reason: 'السبب عند الرفض',
            sources: (count, format) => format.plural(count, { zero: 'لا مصادر', one: 'مصدر واحد', two: 'مصدران', few: `${format.number(count)} مصادر`, many: `${format.number(count)} مصدرًا`, other: `${format.number(count)} مصدر` }),
            waiting: 'في انتظار الإرسال',
            sending: 'يجري الإرسال',
            sent: 'أُرسلت',
            read: 'قُرئت',
            retry: 'إعادة المحاولة',
            previousVersion: 'النسخة السابقة',
            nextVersion: 'النسخة التالية',
            image: 'صورة مرفقة',
            time: (createdAt, format) => format.date(createdAt, { hour: 'numeric', minute: '2-digit' }),
        },
        fa: {
            user: 'شما',
            assistant: 'دستیار',
            reasoningActive: 'در حال فکر کردن',
            reasoning: 'روند فکر',
            responding: 'در حال پاسخ دادن',
            responseComplete: 'پاسخ کامل شد',
            scrollToEnd: 'رفتن به پایان',
            unread: (count, format) => format.count(count, { other: 'پیام تازه' }),
            running: (tool) => `در حال اجرای ${tool}`,
            failed: (tool) => `اجرای ${tool} ناموفق بود`,
            stopped: (tool) => `${tool} متوقف شد`,
            approvalQuestion: (tool) => `اجازهٔ اجرای ${tool} را می‌دهید؟`,
            approve: 'اجازه دادن',
            deny: 'رد کردن',
            approved: 'اجازه داده شد',
            denied: 'رد شد',
            remember: 'دیگر برای این مورد پرسیده نشود',
            reason: 'دلیل، اگر رد می‌کنید',
            sources: (count, format) => format.count(count, { other: 'منبع' }),
            waiting: 'در انتظار ارسال',
            sending: 'در حال ارسال',
            sent: 'فرستاده شد',
            read: 'خوانده شد',
            retry: 'تلاش دوباره',
            previousVersion: 'نسخهٔ پیشین',
            nextVersion: 'نسخهٔ بعدی',
            image: 'تصویر پیوست',
            time: (createdAt, format) => format.date(createdAt, { hour: 'numeric', minute: '2-digit' }),
        },
    },
);

// --- [THREAD]

const ViewportRef = Renderer.ref<HTMLDivElement>('TranscriptViewport');

const MessageRef = Renderer.ref<HTMLElement>('TranscriptMessage');

const ApprovalRef = Renderer.ref<HTMLDivElement>('TranscriptApproval');

const Thread = Part(
    Html.component({
        name: 'Transcript',
        props: Schema.Struct({
            turns: Schema.Array(Schema.Struct({ key: Schema.String, index: Schema.Int })),
            messageIndexes: Schema.Array(Schema.Int),
            firstMessageIndex: Schema.Int,
            itemSize: Schema.Finite,
            canLoadPrevious: Schema.Boolean,
            isStreaming: Schema.Boolean,
            initialPosition: InitialPosition,
            autoScroll: Schema.Boolean,
        }),
        model: Schema.Struct({
            initialTurnKey: Schema.UndefinedOr(Schema.String),
            scrollRequest: Schema.Struct({ id: Schema.Int, position: InitialPosition, behavior: Schema.Literals(['instant', 'smooth']) }),
            lastReadIndex: Schema.Finite,
            isAtEnd: Schema.NullOr(Schema.Boolean),
            requestedFirstIndex: Schema.NullOr(Schema.Int),
            isAutoScrollPaused: Schema.Boolean,
            isComplete: Schema.Boolean,
            approvalInputs: Schema.Record(Schema.String, Schema.Struct({ remember: Schema.Boolean, reason: Schema.String })),
            decisions: Schema.Record(Schema.String, Schema.Boolean),
        }),
        message: Message,
        events: Events,
    }).make({
        init: ({ props: { turns, messageIndexes, initialPosition } }) => ({
            initialTurnKey: turns.at(-1)?.key,
            scrollRequest: { id: 0, position: initialPosition, behavior: 'instant' },
            lastReadIndex: Predicate.isString(initialPosition) ? (messageIndexes.at(-1) ?? -1) : initialPosition.messageIndex,
            isAtEnd: null,
            requestedFirstIndex: null,
            isAutoScrollPaused: false,
            isComplete: false,
            approvalInputs: {},
            decisions: {},
        }),
        onPropsChange: (props, previous) => {
            const lastTurnIndex = props.turns.at(-1)?.index ?? -1;
            const previousTurnIndex = previous.turns.at(-1)?.index ?? -1;
            return props.messageIndexes.at(-1) === previous.messageIndexes.at(-1) && props.isStreaming === previous.isStreaming ? undefined : Message.MessagesChanged({ hasNewTurn: lastTurnIndex > previousTurnIndex, isComplete: previous.isStreaming && !props.isStreaming });
        },
        update: {
            MessagesChanged: ($, { hasNewTurn, isComplete }) =>
                $.evolve({
                    isAutoScrollPaused: false,
                    isComplete,
                    lastReadIndex: hasNewTurn || ($.model.isAtEnd ?? true) ? ($.props.messageIndexes.at(-1) ?? $.model.lastReadIndex) : $.model.lastReadIndex,
                    scrollRequest: hasNewTurn ? { id: $.model.scrollRequest.id + 1, position: $.props.autoScroll ? 'end' : 'last-question', behavior: 'smooth' } : $.model.scrollRequest,
                }),
            Scrolled: ($, { first, last, firstOffset, atEnd, scrolling }) => {
                const { [first]: firstTurn, [last]: lastTurn } = $.props.turns;
                const visibleIndex = atEnd ? $.props.messageIndexes.at(-1) : lastTurn?.index;
                const lastReadIndex = Math.max($.model.lastReadIndex, visibleIndex ?? -1);
                const requestedFirstIndex = first > 0 ? null : $.model.requestedFirstIndex;
                const needsPrevious = first === 0 && $.props.canLoadPrevious && $.props.firstMessageIndex > 0 && requestedFirstIndex !== $.props.firstMessageIndex;
                const next = $.evolve({ lastReadIndex, isAtEnd: atEnd, isAutoScrollPaused: $.model.isAutoScrollPaused && !(atEnd && $.model.isAtEnd === false), requestedFirstIndex: needsPrevious ? $.props.firstMessageIndex : requestedFirstIndex }).emit(
                    ...(scrolling || firstTurn === undefined ? [] : [Events.PositionChanged({ messageIndex: firstTurn.index, offset: firstOffset, unreadCount: countAfter($.props.messageIndexes, lastReadIndex) })]),
                );
                return needsPrevious ? next.run(HtmlCommand.waitForPaint(() => Message.StartRendered())) : next;
            },
            StartRendered: ($) => $.emit(Events.StartReached()),
            ContentPressed: ($) => $.evolve({ isAutoScrollPaused: true }),
            EndRequested: ($) => $.evolve({ isAutoScrollPaused: false, scrollRequest: { id: $.model.scrollRequest.id + 1, position: 'end', behavior: 'smooth' } }).run(HtmlCommand.focus(ViewportRef, () => Component.noop, { preventScroll: true })),
            RememberChanged: ($, { approvalId, remember }) => $.evolve({ approvalInputs: { ...$.model.approvalInputs, [approvalId]: { reason: '', ...$.model.approvalInputs[approvalId], remember } } }),
            ReasonChanged: ($, { approvalId, reason }) => $.evolve({ approvalInputs: { ...$.model.approvalInputs, [approvalId]: { remember: false, ...$.model.approvalInputs[approvalId], reason } } }),
            RetryPressed: ($, { messageIndex }) => $.run(HtmlCommand.focus(MessageRef.at(`${messageIndex}`), () => Component.noop, { preventScroll: true })).emit(Events.RetryPressed({ messageIndex })),
            ApprovalSubmitted: ($, { approvalId, approved }) => {
                const { remember, reason } = $.model.approvalInputs[approvalId] ?? { remember: false, reason: '' };
                return $.evolve({ decisions: { ...$.model.decisions, [approvalId]: approved } })
                    .run(HtmlCommand.focus(ApprovalRef.at(approvalId), () => Component.noop, { preventScroll: true }))
                    .emit(Events.ApprovalSubmitted({ approvalId, approved, remember: approved && remember, ...(!approved && reason.trim() !== '' && { reason: reason.trim() }) }));
            },
        },
        parts: (p, { initialTurnKey, scrollRequest, lastReadIndex, isAtEnd, isAutoScrollPaused, isComplete, approvalInputs, decisions }) => {
            const { turns, messageIndexes, firstMessageIndex, autoScroll, isStreaming } = p.props;
            const lastTurnKey = turns.at(-1)?.key;
            const restingStatus = isComplete ? 'complete' : 'idle';
            const target = Match.value(scrollRequest.position).pipe(
                Match.when('end', () => VirtualListScrollTarget.End()),
                Match.when('last-question', () => VirtualListScrollTarget.Key({ key: lastTurnKey ?? '' })),
                Match.orElse(({ messageIndex, offset }) => VirtualListScrollTarget.Key({ key: `${messageIndex}`, offset })),
            );
            const hiddenAtEnd = (isAtEnd ?? true) ? '' : undefined;
            const viewport = p.part('div', (b) => b.ref(ViewportRef).attrs({ 'data-initializing': isAtEnd === null && turns.length > 0 ? '' : undefined }));
            return p.child(VirtualList, {
                props: { count: turns.length, itemSize: p.props.itemSize, keys: turns.map(({ key }) => key), setSize: firstMessageIndex > 0 ? -1 : turns.length, scrollTo: { target, id: scrollRequest.id, behavior: scrollRequest.behavior }, followEnd: autoScroll && !isAutoScrollPaused && { behavior: 'smooth' } },
                onEmit: { Scrolled: ({ first, last, firstOffset, atEnd, scrolling }) => Message.Scrolled({ first, last, firstOffset, atEnd, scrolling }) },
                parts: (list) => ({
                    items: list.items,
                    unreadCount: countAfter(messageIndexes, lastReadIndex),
                    status: isStreaming ? ('streaming' as const) : restingStatus,
                    getDecision: (approvalId: string) => decisions[approvalId],
                    viewport: <Builder extends View.PartTarget<'div'>>(builder: Builder) => viewport(list.viewport(builder)),
                    list: p.part(list.list, (b) => b.on('pointerdown', Message.ContentPressed()).on('keydown', Message.ContentPressed())),
                    item: list.item,
                    turn: p.part((b, key: string) => b.attrs({ 'data-fill': key === lastTurnKey && key !== initialTurnKey ? '' : undefined })),
                    scrollButton: p.part('button', (b) => b.attrs({ type: 'button', 'data-ending-style': hiddenAtEnd, inert: hiddenAtEnd }).on('click', Message.EndRequested())),
                    message: p.part('article', (b, messageIndex: number) => b.ref(MessageRef.at(`${messageIndex}`)).attr('tabindex', '-1')),
                    retryButton: p.part('button', (b, messageIndex: number) => b.attr('type', 'button').on('click', Message.RetryPressed({ messageIndex }))),
                    approval: p.part('div', (b, approvalId: string) => b.ref(ApprovalRef.at(approvalId)).attrs({ role: 'group', tabindex: '-1' })),
                    rememberCheckbox: p.part('input', (b, approvalId: string) =>
                        b
                            .attr('type', 'checkbox')
                            .checked(approvalInputs[approvalId]?.remember ?? false)
                            .on('change', ({ checked }) => Message.RememberChanged({ approvalId, remember: checked })),
                    ),
                    reasonInput: p.part('input', (b, approvalId: string) =>
                        b
                            .attr('type', 'text')
                            .value(approvalInputs[approvalId]?.reason ?? '')
                            .on('input', ({ value }) => Message.ReasonChanged({ approvalId, reason: value })),
                    ),
                    approvalButton: p.part('button', (b, response: Pick<typeof ApprovalResponse.Type, 'approvalId' | 'approved'>) => b.attr('type', 'button').on('click', Message.ApprovalSubmitted(response))),
                }),
            });
        },
    }),
);

// --- [VIEW]

function Transcript<Msg, R = never, T extends Record.ReadonlyRecord<string, Tool.Any> = Record.ReadonlyRecord<string, Tool.Any>>(h: Localized<Msg>, options: TranscriptOptions<Msg, R, T>): View.Child<Msg, R>;
function Transcript<Msg, R>(
    h: Localized<Msg>,
    options: Omit<TranscriptOptions<Msg, R, Record.ReadonlyRecord<string, Tool.Any>>, 'streamParts' | 'toolkit' | 'tools'> & {
        readonly streamParts?: readonly Response.AnyPart[] | null;
        readonly toolkit?: { readonly tools: Record.ReadonlyRecord<string, { readonly annotations: Context.Context<never> }> };
        readonly tools?: Record.ReadonlyRecord<string, { describe(params: unknown, result: unknown): ToolLabels<Msg, R> }['describe'] | undefined>;
    },
): View.Child<Msg, R> {
    const { key, label, messages, firstMessageIndex = 0, itemSize = 240, streamParts = null, toolkit, tools = {}, describeMessage = Function.constant({}), actions, renderSeparator, renderCodeBlock, empty, initialPosition = 'end', autoScroll = true, onPositionChange, onLoadPrevious, onApprovalResponse } = options;
    const text = translations(h.reads.locale);
    const isStreaming = streamParts !== null;
    const allMessages = streamParts === null ? messages : [...messages, ...toMessages(streamParts)];
    const turns = groupTurns(allMessages, firstMessageIndex);
    const responseParts = allMessages.flatMap(({ role, content }): readonly (Prompt.AssistantMessagePart | Prompt.ToolMessagePart)[] => (role === 'assistant' || role === 'tool' ? content : []));
    const toolResults = new Map(responseParts.flatMap((part) => (part.type === 'tool-result' ? [[part.id, part] as const] : [])));
    const toolCalls = new Map(responseParts.flatMap((part) => (part.type === 'tool-call' ? [[part.id, part] as const] : [])));
    const approvalResponses = new Map(responseParts.flatMap((part) => (part.type === 'tool-approval-response' ? [[part.approvalId, part] as const] : [])));
    const lastPart = responseParts.at(-1);
    const createButton = (size: 'xs' | 's', variant: 'solid' | 'outline' | 'ghost') => Part(h.button.attr('type', 'button'), 'button', { size, variant });
    const renderDocument = (part: Prompt.TextPart | Prompt.ReasoningPart, id: string) => {
        const document = parseDocument(part);
        const busy = isStreaming && part === lastPart;
        const views = renderCodeBlock === undefined ? {} : { CodeBlock: (_: Html.H<Msg>, block: Markdown.CodeBlock) => renderCodeBlock({ code: block.value, ...Record.getSomes({ language: block.language, meta: block.meta }), streaming: busy && block === document.blocks.at(-1) }) };
        return Prose(h, { document, level: 3, idPrefix: `${key ?? 'message'}-${id}`, busy, views });
    };
    const getTool = (name: string) => Option.flatMap(Option.fromUndefinedOr(toolkit), (kit) => Record.get(kit.tools, name));
    const getToolTitle = (name: string): string =>
        Option.getOrElse(
            Option.flatMap(getTool(name), ({ annotations }) => Context.getOption(annotations, Tool.Title)),
            () => name,
        );

    const renderFile = (part: Prompt.FilePart): View.Children<Msg, R>[number] => {
        const url = toFileUrl(part);
        const badge = Part(h.span, 'badge', { tone: 'neutral' }).children(part.fileName ?? part.mediaType);
        const link = url.startsWith('http') && Markdown.isAllowedUrl(url) ? h.a.attr('href', url).children(badge) : badge;
        return part.mediaType.startsWith('image/') ? h.img.attrs({ class: 'part-Transcript-image', src: url, alt: part.fileName ?? text.image, loading: 'lazy' }) : link;
    };

    const renderToolCall = (call: Prompt.ToolCallPart): View.Children<Msg, R>[number] => {
        const result = toolResults.get(call.id);
        const describeTool = call.params === undefined ? undefined : Option.getOrUndefined(Record.get(tools, call.name));
        const output = result?.isFailure === false ? result.result : undefined;
        const toolTitle = getToolTitle(call.name);
        const labels = describeTool?.(call.params, output) ?? { running: text.running(toolTitle), done: toolTitle };
        const pendingStatus = isStreaming ? 'running' : 'stopped';
        const resultStatus = result?.isFailure === true ? 'failed' : 'done';
        const status = result === undefined ? pendingStatus : resultStatus;
        const title = { running: labels.running, done: labels.done, failed: labels.failed ?? text.failed(toolTitle), stopped: text.stopped(toolTitle) }[status];
        const attributes = { class: 'part-Transcript-toolCall', 'data-status': status };
        return labels.children === undefined ? h.p.key(call.id).attrs(attributes).children(title) : Part(h.details.key(call.id).attrs(attributes), 'disclosure').children(h.summary.children(title), h.div.children(labels.children()));
    };

    const renderReasoning = (part: Prompt.ReasoningPart, id: string): View.Children<Msg, R>[number] => {
        const isActive = isStreaming && part === lastPart;
        return Part(h.details.key(id).attrs({ class: 'part-Transcript-reasoning', 'data-active': isActive ? '' : undefined }), 'disclosure').children(
            h.summary.children(
                h.span
                    .key(isActive ? 'active' : 'complete')
                    .attrs({ 'data-presence': isStreaming ? 'added' : 'initial', 'data-phase': isActive ? 'infinite' : undefined })
                    .style(Presence.style({ enter: { opacity: 0, filter: 'blur(2px)' } }))
                    .children(isActive ? text.reasoningActive : text.reasoning),
            ),
            h.div.attr('dir', 'auto').children(renderDocument(part, id)),
        );
    };

    const renderVersions = ({ index, count, onSelect }: NonNullable<MessageDetails<Msg>['versions']>): View.Children<Msg, R> => [
        createButton('xs', 'ghost')
            .attrs({ 'aria-label': text.previousVersion, 'aria-disabled': index === 0 ? 'true' : undefined })
            .on('click', () => (index === 0 ? undefined : onSelect(index - 1)))
            .children(Icon(h, ChevronLeft, { directional: true })),
        h.span.children(Localized.text(h.reads.locale).position({ position: index + 1, count })),
        createButton('xs', 'ghost')
            .attrs({ 'aria-label': text.nextVersion, 'aria-disabled': index + 1 === count ? 'true' : undefined })
            .on('click', () => (index + 1 === count ? undefined : onSelect(index + 1)))
            .children(Icon(h, ChevronRight, { directional: true })),
    ];

    const renderText = (part: Prompt.TextPart): View.Children<Msg, R>[number] => (Predicate.hasProperty(part.options, 'mention') ? Part(h.span.class('part-Transcript-mention'), 'badge', { tone: 'accent' }).children(part.text) : part.text);

    const renderUserPart = (part: Prompt.UserMessagePart): View.Children<Msg, R>[number] => (part.type === 'file' ? renderFile(part) : renderText(part));

    const getRetryMessage = (index: number): Msg | undefined => {
        const message = allMessages[index - firstMessageIndex];
        const { delivery }: MessageDetails<Msg> = message?.role === 'user' || message?.role === 'assistant' ? describeMessage(message, index) : {};
        return Predicate.isObject(delivery) ? delivery.onRetry : undefined;
    };

    const getToolName = (id: string) => toolCalls.get(id)?.name ?? id;
    const getApprovalQuestion = ({ toolCallId }: Prompt.ToolApprovalRequestPart): string => text.approvalQuestion(getToolTitle(getToolName(toolCallId)));

    return Thread(h, {
        ...(key !== undefined && { key }),
        props: {
            turns: turns.map((turn) => Struct.pick(turn, ['key', 'index'])),
            messageIndexes: turns.flatMap((turn) => turn.messages.flatMap(({ message, index }) => (message.role === 'tool' ? [] : [index]))),
            firstMessageIndex,
            itemSize,
            canLoadPrevious: onLoadPrevious !== undefined,
            isStreaming,
            initialPosition,
            autoScroll,
        },
        onEmit: {
            ApprovalSubmitted: (response) => onApprovalResponse?.(ApprovalResponse.make(response)),
            PositionChanged: ({ messageIndex, offset, unreadCount }) => onPositionChange?.({ messageIndex, offset, unreadCount }),
            StartReached: () => onLoadPrevious,
            RetryPressed: ({ messageIndex }) => getRetryMessage(messageIndex),
        },
        view: (thread) => {
            const getApproval = (approvalId: string): boolean | undefined => approvalResponses.get(approvalId)?.approved ?? thread.getDecision(approvalId);
            const pendingApproval = responseParts.find((part): part is Prompt.ToolApprovalRequestPart => part.type === 'tool-approval-request' && getApproval(part.approvalId) === undefined);

            const renderApproval = (request: Prompt.ToolApprovalRequestPart): View.Children<Msg, R>[number] => {
                const { approvalId, toolCallId } = request;
                const toolName = getToolName(toolCallId);
                const response = approvalResponses.get(approvalId);
                const approved = getApproval(approvalId);
                const canRemember = Option.exists(getTool(toolName), ({ annotations }) => !Context.get(annotations, Tool.Destructive));
                const question = getApprovalQuestion(request);
                const outcome = [approved === true ? text.approved : text.denied, ...Array.fromNullishOr(response?.reason)].join(': ');
                return thread
                    .approval(Part(h.div.key(approvalId).attr('aria-label', question), 'card', { size: 's' }), approvalId)
                    .children(
                        h.p.children(question),
                        approved === undefined
                            ? [
                                  canRemember ? h.label.children(thread.rememberCheckbox(h.input, approvalId), ' ', text.remember) : undefined,
                                  thread.reasonInput(Part(h.input.attrs({ 'aria-label': text.reason, placeholder: text.reason }), 'inputGroup', { size: 's' }), approvalId),
                                  h.div.class('part-Transcript-approvalActions').children(thread.approvalButton(createButton('s', 'solid'), { approvalId, approved: true }).children(text.approve), thread.approvalButton(createButton('s', 'outline'), { approvalId, approved: false }).children(text.deny)),
                              ]
                            : h.p.attr('role', 'status').children(outcome),
                    );
            };

            const renderAssistantPart = (part: Prompt.AssistantMessagePart, id: string): View.Children<Msg, R>[number] =>
                Match.value(part).pipe(
                    Match.discriminators('type')({
                        file: renderFile,
                        reasoning: (reasoning) => renderReasoning(reasoning, id),
                        'tool-call': renderToolCall,
                        'tool-approval-request': renderApproval,
                        text: (textPart) => h.div.key(id).attrs({ class: 'part-Transcript-text', dir: 'auto' }).children(renderDocument(textPart, id)),
                    }),
                    Match.orElse(() => undefined),
                );

            const renderFooter = (message: ConversationMessage, index: number, { delivery, sources = [], versions }: MessageDetails<Msg>): View.Children<Msg, R> => [
                sources.length === 0
                    ? undefined
                    : Part(h.details.class('part-Transcript-sources'), 'disclosure').children(
                          h.summary.children(h.span.attrs({ class: 'part-Transcript-sourceInitials', 'aria-hidden': 'true' }).children(sources.slice(0, 3).map(({ id, title }) => h.span.key(id).children(title.slice(0, 1)))), text.sources(sources.length)),
                          h.ul.children(sources.map((source) => h.li.key(source.id).children(source.sourceType === 'url' && Markdown.isAllowedUrl(source.url.href) ? h.a.attrs({ href: source.url.href, rel: 'noreferrer' }).children(source.title) : source.title))),
                      ),
                h.div
                    .class('part-Transcript-footer')
                    .children(
                        versions === undefined ? undefined : renderVersions(versions),
                        Predicate.isObject(delivery) ? [Part(h.span.attr('role', 'alert'), 'error').children(delivery.error), thread.retryButton(createButton('xs', 'outline'), index).children(text.retry)] : undefined,
                        Predicate.isString(delivery) ? h.span.children(text[delivery]) : undefined,
                        isStreaming && index === firstMessageIndex + allMessages.length - 1 ? undefined : actions?.(message, index),
                    ),
            ];

            const renderMessage = (message: ConversationMessage, index: number): View.Children<Msg, R>[number] => {
                const details: MessageDetails<Msg> = describeMessage(message, index);
                const time = details.createdAt === undefined ? undefined : text.time(details.createdAt);
                const authorName = details.author?.name ?? (message.role === 'user' ? text.user : text.assistant);
                const avatar = details.author === undefined ? undefined : DisplayAvatar(h, { ...details.author, size: 's' });
                const header = details.author === undefined && time === undefined ? undefined : h.div.attrs({ class: 'part-Transcript-header', 'aria-hidden': 'true' }).children(avatar, h.span.children(authorName), time === undefined ? undefined : h.span.children(time));
                return thread
                    .message(h.article, index)
                    .key(`${index}`)
                    .attrs({ 'data-role': message.role, 'aria-label': [authorName, ...Array.fromNullishOr(time)].join(', ') })
                    .children(header, message.role === 'user' ? h.div.attrs({ class: 'part-Transcript-bubble', dir: 'auto' }).children(message.content.map(renderUserPart)) : message.content.map((part, partIndex) => renderAssistantPart(part, `${index}-${partIndex}`)), renderFooter(message, index, details));
            };

            const renderTurn = (turnIndex: number) =>
                Array.fromNullishOr(turns[turnIndex]).map((turn) =>
                    thread.item({ element: thread.turn(h.li.key(turn.key), turn.key), index: turnIndex }).children(
                        renderSeparator?.(turns[turnIndex - 1]?.messages.at(-1)?.message, turn.question),
                        turn.messages.map(({ message, index }) => (message.role === 'tool' ? undefined : renderMessage(message, index))),
                    ),
                );

            return h.div
                .class('part-Transcript')
                .children(
                    thread.viewport(h.div.attrs({ role: 'region', 'aria-label': label })).children(turns.length === 0 ? empty : undefined, thread.list(h.ol).children(thread.items.flatMap(renderTurn))),
                    thread.scrollButton(Part(h.button.attr('data-presence', 'initial'), 'button', { size: 's', variant: 'elevated' })).children(thread.unreadCount > 0 ? text.unread(thread.unreadCount) : text.scrollToEnd),
                    h.output.attrs({ class: 'part-Transcript-status', 'data-visually-hidden': '' }).children(pendingApproval === undefined ? { streaming: text.responding, complete: text.responseComplete, idle: '' }[thread.status] : getApprovalQuestion(pendingApproval)),
                );
        },
    });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Transcript };
