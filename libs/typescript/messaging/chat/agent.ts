import { Array, Effect, Function, Match, Number, Option, Ref, Result, Schema, Stream, String, Struct, UndefinedOr } from 'effect';
import { Prompt, type Response, type Tool } from 'effect/ai';
import { Chat, type ChatAdapter, ChatInteraction, ChatMarkdown, type ChatMessage, type ChatThread } from 'effect/chat';

// --- [MODELS] --------------------------------------------------------------------------

class Payload extends Schema.Opaque<Payload>()(Schema.Struct({ approvalId: Schema.NonEmptyString })) {}

class Decision extends Schema.Opaque<Decision>()(
    Schema.Struct({
        ...Payload.fields,
        ...Struct.pick(Prompt.ToolApprovalResponsePart.fields, ['approved', 'reason']),
        ...Struct.pick(ChatInteraction.ButtonClicked.fields, ['userId', 'thread', 'messageId']),
    }),
) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const degradeContent = ({ capabilities, limits, platform }: ChatAdapter.Descriptor, { markdown, replyTo, files = [], actions = [] }: Parameters<ChatAdapter.Ops['post']>[1]) => {
    const reply = Result.liftPredicate(
        replyTo,
        (quoted) => quoted === undefined || capabilities.has('replyTo'),
        () => ({ capability: 'replyTo', notes: [] }) as const,
    );
    const attached = Result.liftPredicate(
        files,
        ({ length }) => length === 0 || capabilities.has('files'),
        (lost) => ({ capability: 'files', notes: [`Attachments unavailable on ${platform}: ${lost.map(({ name }) => name).join(', ')}`] }) as const,
    );
    const [, placed] = Array.mapAccum(actions, limits.actionsPerMessage ?? 0, (left, action) => {
        const refusal = Match.valueTags(action, {
            LinkButton: ({ label, url }) => ({ capability: 'buttons', notes: [`- [${label}](${url})`] }) as const,
            Button: ({ label }) => ({ capability: 'buttons', notes: [`- ${label}`] }) as const,
            Select: ({ placeholder = 'Options', options }) => ({ capability: 'selects', notes: [`- ${placeholder}: ${options.map(({ label }) => label).join(', ')}`] }) as const,
        });
        const placement = Result.liftPredicate(action, Function.constant(left > 0 && capabilities.has(refusal.capability)), Function.constant(refusal));
        return [Result.match(placement, { onSuccess: () => left - 1, onFailure: () => left }), placement];
    });
    const refused = Array.getFailures([reply, attached, ...placed]);
    return {
        markdown: [markdown, refused.flatMap(({ notes }) => notes).join('\n')].filter(String.isNonEmpty).join('\n\n'),
        replyTo: Result.getOrUndefined(reply),
        files: Result.getOrElse(attached, () => []),
        actions: Array.getSuccesses(placed),
        degraded: Array.dedupe(refused.map(({ capability }) => capability)),
    };
};

const hydratePrompt = Effect.fn('Agent.hydratePrompt')(function* (
    thread: ChatThread.ChatThread,
    options: {
        readonly system?: string | undefined;
        readonly maxMessages?: number | undefined;
        readonly from?: string | undefined;
        readonly includeOpener?: boolean | undefined;
        readonly fallbackMessages?: readonly ChatMessage.ChatMessage[] | undefined;
        readonly attachments?: { readonly maxBytes: number; readonly maxFiles?: number | undefined; readonly accept?: ((attachment: ChatMessage.Attachment) => boolean) | undefined } | undefined;
        readonly formatUserMessage?: ((message: ChatMessage.ChatMessage) => string) | undefined;
    } = {},
) {
    const { system, from, maxMessages = 50, includeOpener = true, fallbackMessages = [], attachments, formatUserMessage = ({ author: { id, name = id }, text }) => (String.isNonEmpty(name) ? `[${name}]: ${text}` : text) } = options;
    const chat = yield* Chat.Chat;
    const { capabilities } = yield* chat.descriptor(thread.platform);
    const history = yield* chat.history(thread, { direction: 'backward', from }).pipe(Stream.take(maxMessages), Stream.runCollect, Effect.when(Effect.succeed(capabilities.has('history'))));
    const { source, collected } = Option.match(history, { onNone: () => ({ source: 'fallback' as const, collected: fallbackMessages }), onSome: (read) => ({ source: 'history' as const, collected: Array.reverse(read) }) });
    const opener = yield* chat.opener(thread).pipe(Effect.when(Effect.succeed(includeOpener && capabilities.has('opener'))), Effect.map(Option.flatten));
    const messages = [...Array.fromOption(opener).filter((root) => !collected.some(({ id }) => id === root.id)), ...collected];
    const budget = yield* Ref.make(attachments?.maxFiles ?? Infinity);
    const hydrateFiles = UndefinedOr.match(attachments, {
        onUndefined: () => () => Effect.succeed<[never[], never[]]>([[], []]),
        onDefined: ({ maxBytes, accept = Function.constTrue }) =>
            Effect.partition((attachment: ChatMessage.Attachment) =>
                Effect.succeed(attachment).pipe(
                    Effect.filterOrFail(Function.constant(capabilities.has('download')), () => ({ _tag: 'Unsupported' as const })),
                    Effect.filterOrFail(accept, () => ({ _tag: 'Filtered' as const })),
                    Effect.filterOrFail(
                        ({ size = 0 }) => size <= maxBytes,
                        () => ({ _tag: 'TooLarge' as const }),
                    ),
                    Effect.andThen(Ref.getAndUpdate(budget, Number.decrement)),
                    Effect.filterOrFail(Number.isGreaterThan(0), () => ({ _tag: 'OverLimit' as const })),
                    Effect.andThen(() => Stream.mkUint8Array(chat.download(thread, attachment, { maxBytes })).pipe(Effect.mapError((error) => ({ _tag: 'Failed' as const, error })))),
                    Effect.mapBoth({
                        onSuccess: (data) => Prompt.filePart({ mediaType: attachment.contentType ?? 'application/octet-stream', fileName: attachment.name, data }),
                        onFailure: (reason) => ({ attachment, reason }),
                    }),
                ),
            ),
    });
    const hydrated = yield* Effect.forEach(
        messages,
        Match.type<ChatMessage.ChatMessage>().pipe(
            Match.when({ author: { isSelf: true } }, ({ text }) => Effect.succeed([Prompt.assistantMessage({ content: [Prompt.textPart({ text })] }), []] as const)),
            Match.orElse((message) => Effect.map(hydrateFiles(message.attachments), ([files, refused]) => [Prompt.userMessage({ content: [...[Prompt.textPart({ text: formatUserMessage(message) })].filter(({ text }) => String.isNonEmpty(text) || files.length === 0), ...files] }), refused] as const)),
        ),
    );
    const [turns, skipped] = Array.unzip(hydrated);
    return {
        prompt: Prompt.fromMessages([...Array.fromNullishOr(system).map((content) => Prompt.systemMessage({ content })), ...turns]),
        messages,
        source,
        skippedAttachments: skipped.flat(),
    };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const approve = ChatInteraction.button('tool_approve', { label: 'Approve', style: 'primary', value: Payload });
const reject = ChatInteraction.button('tool_reject', { label: 'Reject', style: 'danger', value: Payload });
const actions = (approvalId: string, labels?: { readonly approve?: string | undefined; readonly reject?: string | undefined }) => [approve.of({ approvalId }, { label: labels?.approve }), reject.of({ approvalId }, { label: labels?.reject })] as const;

const Approval = {
    Payload,
    Decision,
    approve,
    reject,
    actions,
    toPromptMessage: (decision: Decision) => Prompt.toolMessage({ content: [Prompt.toolApprovalResponsePart(Struct.pick(decision, ['approvalId', 'approved', 'reason']))] }),
    postRequest: Effect.fn('Agent.Approval.postRequest')(function* (
        thread: ChatThread.ChatThread,
        request: Pick<Response.ToolApprovalRequestPart, 'approvalId' | 'toolCallId'> & {
            readonly toolName?: string | undefined;
            readonly summary?: string | undefined;
            readonly labels?: Parameters<typeof actions>[1];
            readonly edit?: { readonly messageId: string; readonly markdownPrefix?: string | undefined } | undefined;
        },
    ) {
        const chat = yield* Chat.Chat;
        const descriptor = yield* chat.descriptor(thread.platform);
        const subject = UndefinedOr.match(request.toolName, { onUndefined: () => `Tool call \`${request.toolCallId}\``, onDefined: (name) => `Tool \`${name}\` (\`${request.toolCallId}\`)` });
        const { degraded, ...rendered } = degradeContent(descriptor, { markdown: [`${subject} requires approval.`, ...Array.fromNullishOr(request.summary)].join('\n\n'), actions: actions(request.approvalId, request.labels) });
        const messageId = yield* Option.fromUndefinedOr(request.edit).pipe(
            Option.filter(() => descriptor.capabilities.has('edit')),
            Option.match({
                onNone: () => Effect.map(chat.post(thread, rendered), ({ id }) => id),
                onSome: ({ messageId: id, markdownPrefix }) => Effect.as(chat.edit(thread, id, { markdown: [...Array.fromNullishOr(markdownPrefix), rendered.markdown].join('\n\n'), actions: rendered.actions }), id),
            }),
        );
        return { messageId, degraded };
    }),
    group: <R = never>(onDecision: (decision: Decision) => Effect.Effect<ChatInteraction.ClickReply, never, R>) => {
        const group = ChatInteraction.group(approve, reject);
        const toDecision = (approved: boolean) => (click: ChatInteraction.Click<Payload>) => onDecision({ ...click.value, approved, ...Struct.pick(click, ['userId', 'thread', 'messageId']) });
        return { group, layer: group.toLayer({ [approve.id]: toDecision(true), [reject.id]: toDecision(false) }) };
    },
};

const Agent = {
    Approval,
    degradeContent,
    hydratePrompt,
    streamReply: Effect.fnUntraced(function* <Tools extends Record<string, Tool.Any>, Mode extends Response.ToolParametersMode = 'decoded', E = never, R = never, RPart = never>(
        thread: ChatThread.ChatThread,
        parts: Stream.Stream<Response.StreamPart<Tools, Mode>, E, R>,
        { stopSignal, ...options }: ChatMarkdown.Options<RPart> & { readonly recipient?: string | undefined; readonly stopSignal?: Effect.Effect<void> | undefined } = {},
    ) {
        const recorded = yield* Ref.make(Array.empty<Response.StreamPart<Tools, Mode>>());
        const deltas = Stream.filterMapEffect(parts, (part) => (part.type === 'text-delta' ? Effect.succeed(Result.succeed(part.delta)) : Ref.update(recorded, Array.append(part)).pipe(Effect.as(Result.failVoid))));
        const markdown = yield* ChatMarkdown.stream(thread, UndefinedOr.match(stopSignal, { onUndefined: () => deltas, onDefined: (signal) => Stream.interruptWhen(deltas, signal) }), options);
        const seen = yield* Ref.get(recorded);
        return {
            markdown,
            approvalRequests: seen.filter((part) => part.type === 'tool-approval-request'),
            toolCalls: seen.filter((part) => part.type === 'tool-call'),
            finishReason: Array.findLast(seen, (part) => part.type === 'finish').pipe(Option.map(({ reason }) => reason)),
        };
    }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Agent };
