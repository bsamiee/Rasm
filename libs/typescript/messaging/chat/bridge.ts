import { Array, Effect, Function, Match, Option, Ref, Result, Schema, Stream, String, Struct } from 'effect';
import * as Ai from 'effect/ai';
import { Chat, type ChatAdapter, type ChatError, ChatInteraction, ChatMarkdown, type ChatMessage, type ChatThread, type ChatUi } from 'effect/chat';

// --- [TYPES] ---------------------------------------------------------------------------

interface HydrateContext {
    readonly chat: Chat.Chat['Service'];
    readonly thread: ChatThread.ChatThread;
    readonly canDownload: boolean;
    readonly attachmentConfig: { readonly maxBytes: number; readonly maxFiles?: number | undefined; readonly accept?: ((attachment: ChatMessage.Attachment) => boolean) | undefined } | undefined;
    readonly remainingBudget: Ref.Ref<number>;
    readonly formatUser: (message: ChatMessage.ChatMessage) => string;
}

interface HydratedMessage {
    readonly message: Ai.Prompt.Message;
    readonly skipped: readonly { readonly attachment: ChatMessage.Attachment; readonly reason: string }[];
}

interface ReplyStreamState<Tools extends Record<string, Ai.Tool.Any>, Mode extends Ai.Response.ToolParametersMode> {
    readonly approvalRequests: readonly Ai.Response.ToolApprovalRequestPart[];
    readonly toolCalls: readonly Ai.Response.ToolCallParts<Tools, Mode>[];
    readonly finishReason: Option.Option<Ai.Response.FinishReason>;
}

// --- [MODELS] --------------------------------------------------------------------------

class ApprovalPayload extends Schema.Opaque<ApprovalPayload>()(Schema.Struct({ approvalId: Schema.NonEmptyString })) {}

class ApprovalDecision extends Schema.Opaque<ApprovalDecision>()(
    Schema.Struct({
        ...ApprovalPayload.fields,
        approved: Ai.Prompt.ToolApprovalResponsePart.fields.approved,
        ...Struct.pick(ChatInteraction.ButtonClicked.fields, ['userId', 'thread', 'messageId']),
        reason: Schema.optionalKey(Schema.String),
    }),
) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const renderActionFallback = (action: ChatUi.Action) =>
    Match.valueTags(action, {
        LinkButton: ({ label, url }) => `- [${label}](${url})`,
        Button: ({ label }) => `- ${label}`,
        Select: ({ placeholder, options }) => `- ${placeholder ?? 'Options'}: ${options.map(({ label }) => label).join(', ')}`,
    });

const degradeContent = ({ capabilities, limits, platform }: ChatAdapter.Descriptor, content: { readonly markdown: string; readonly replyTo?: ChatMessage.ReplyTo | undefined; readonly files?: readonly ChatAdapter.File[] | undefined; readonly actions?: readonly ChatUi.Action[] | undefined }) => {
    const replyTo = content.replyTo !== undefined && capabilities.has('replyTo') ? content.replyTo : undefined;
    const files = content.files !== undefined && content.files.length > 0 && capabilities.has('files') ? content.files : undefined;
    const droppedFiles = content.files !== undefined && files === undefined ? content.files : [];
    const maxActions = limits.actionsPerMessage ?? 0;
    const [, classified] = Array.mapAccum(content.actions ?? [], 0, (count, action): readonly [number, Result.Result<ChatUi.Action, { readonly action: ChatUi.Action; readonly capability: ChatError.Capability }>] => {
        const capability: ChatError.Capability = action._tag === 'Select' ? 'selects' : 'buttons';
        return capabilities.has(capability) && count < maxActions ? [count + 1, Result.succeed(action)] : [count, Result.fail({ action, capability })];
    });
    const [kept, droppedItems] = Array.partition(classified, Function.identity);
    const degraded: readonly ChatError.Capability[] = [...(content.replyTo !== undefined && replyTo === undefined ? (['replyTo'] as const) : []), ...(droppedFiles.length > 0 ? (['files'] as const) : []), ...Array.dedupe(droppedItems.map(({ capability }) => capability))];
    const notes = [...(droppedFiles.length > 0 ? [`Attachments unavailable on ${platform}: ${droppedFiles.map(({ name }) => name).join(', ')}`] : []), ...droppedItems.map(({ action }) => renderActionFallback(action))];
    return {
        markdown: notes.length === 0 ? content.markdown : [content.markdown, notes.join('\n')].filter(String.isNonEmpty).join('\n\n'),
        replyTo,
        files,
        actions: kept.length > 0 ? kept : undefined,
        degraded,
    };
};

const hydrateAttachment = Effect.fnUntraced(function* (
    chat: Chat.Chat['Service'],
    thread: ChatThread.ChatThread,
    attachment: ChatMessage.Attachment,
    canDownload: boolean,
    config: { readonly maxBytes: number; readonly maxFiles?: number | undefined; readonly accept?: ((attachment: ChatMessage.Attachment) => boolean) | undefined },
    remainingBudget: Ref.Ref<number>,
) {
    yield* canDownload ? Effect.void : Effect.fail({ attachment, reason: 'download_unsupported' as const });
    yield* config.accept !== undefined && !config.accept(attachment) ? Effect.fail({ attachment, reason: 'filtered' as const }) : Effect.void;
    yield* attachment.size !== undefined && attachment.size > config.maxBytes ? Effect.fail({ attachment, reason: 'too_large' as const }) : Effect.void;
    const acquired = yield* Ref.modify(remainingBudget, (left) => (left <= 0 ? ([false, 0] as const) : ([true, left - 1] as const)));
    yield* acquired ? Effect.void : Effect.fail({ attachment, reason: 'max_files_exceeded' as const });
    return yield* chat.download(thread, attachment, { maxBytes: config.maxBytes }).pipe(
        Stream.mkUint8Array,
        Effect.mapBoth({
            onSuccess: (data) => Ai.Prompt.filePart({ mediaType: attachment.contentType ?? 'application/octet-stream', ...(attachment.name === undefined ? {} : { fileName: attachment.name }), data }),
            onFailure: (error) => ({ attachment, reason: error.reason._tag }),
        }),
    );
});

const hydrateUserMessage = Effect.fnUntraced(function* (message: ChatMessage.ChatMessage, context: HydrateContext): Effect.fn.Return<HydratedMessage> {
    const { attachmentConfig } = context;
    const [files, skipped]: readonly [readonly Ai.Prompt.FilePart[], readonly { readonly attachment: ChatMessage.Attachment; readonly reason: string }[]] =
        attachmentConfig === undefined ? [[], []] : yield* Effect.partition(message.attachments, (attachment) => hydrateAttachment(context.chat, context.thread, attachment, context.canDownload, attachmentConfig, context.remainingBudget));
    const text = context.formatUser(message);
    return { message: Ai.Prompt.userMessage({ content: [...(String.isNonEmpty(text) || files.length === 0 ? [Ai.Prompt.textPart({ text })] : []), ...files] }), skipped };
});

const recordFinishPart = <Tools extends Record<string, Ai.Tool.Any>, Mode extends Ai.Response.ToolParametersMode>(state: ReplyStreamState<Tools, Mode>, part: Ai.Response.StreamPart<Tools, Mode>): ReplyStreamState<Tools, Mode> => (part.type === 'finish' ? { ...state, finishReason: Option.some(part.reason) } : state);

const recordToolOrFinishPart = <Tools extends Record<string, Ai.Tool.Any>, Mode extends Ai.Response.ToolParametersMode>(state: ReplyStreamState<Tools, Mode>, part: Ai.Response.StreamPart<Tools, Mode>): ReplyStreamState<Tools, Mode> =>
    part.type === 'tool-call' ? { ...state, toolCalls: [...state.toolCalls, part] } : recordFinishPart(state, part);

const recordStreamPart = <Tools extends Record<string, Ai.Tool.Any>, Mode extends Ai.Response.ToolParametersMode>(state: ReplyStreamState<Tools, Mode>, part: Ai.Response.StreamPart<Tools, Mode>): ReplyStreamState<Tools, Mode> =>
    part.type === 'tool-approval-request' ? { ...state, approvalRequests: [...state.approvalRequests, part] } : recordToolOrFinishPart(state, part);

const hydratePrompt = Effect.fn('Bridge.hydratePrompt')(function* (
    thread: ChatThread.ChatThread,
    options?: {
        readonly system?: string | undefined;
        readonly maxMessages?: number | undefined;
        readonly from?: string | undefined;
        readonly includeOpener?: boolean | undefined;
        readonly fallbackMessages?: readonly ChatMessage.ChatMessage[] | undefined;
        readonly attachments?: { readonly maxBytes: number; readonly maxFiles?: number | undefined; readonly accept?: ((attachment: ChatMessage.Attachment) => boolean) | undefined } | undefined;
        readonly formatUserMessage?: ((message: ChatMessage.ChatMessage) => string) | undefined;
    },
) {
    const chat = yield* Chat.Chat;
    const descriptor = yield* chat.descriptor(thread.platform);
    const hasHistory = descriptor.capabilities.has('history');
    const collected = hasHistory ? Array.reverse(yield* chat.history(thread, { direction: 'backward', from: options?.from }).pipe(Stream.take(options?.maxMessages ?? 50), Stream.runCollect)) : [...(options?.fallbackMessages ?? [])];
    const opener = (options?.includeOpener ?? true) && descriptor.capabilities.has('opener') ? yield* chat.opener(thread) : Option.none<ChatMessage.ChatMessage>();
    const messages = Option.match(opener, { onNone: () => collected, onSome: (root) => (collected.some(({ id }) => id === root.id) ? collected : [root, ...collected]) });
    const attachmentConfig = options?.attachments;
    const canDownload = attachmentConfig !== undefined && descriptor.capabilities.has('download');
    const remainingBudget = yield* Ref.make(attachmentConfig?.maxFiles ?? Number.POSITIVE_INFINITY);
    const formatUser = options?.formatUserMessage ?? (({ author, text }: ChatMessage.ChatMessage) => (String.isNonEmpty(author.name ?? author.id) ? `[${author.name ?? author.id}]: ${text}` : text));
    const hydrateContext: HydrateContext = { chat, thread, canDownload, attachmentConfig, remainingBudget, formatUser };
    const hydrateMessage = (message: ChatMessage.ChatMessage): Effect.Effect<HydratedMessage> => (message.author.isSelf ? Effect.succeed<HydratedMessage>({ message: Ai.Prompt.assistantMessage({ content: [Ai.Prompt.textPart({ text: message.text })] }), skipped: [] }) : hydrateUserMessage(message, hydrateContext));
    const hydrated = yield* Effect.forEach(messages, hydrateMessage);
    const source: 'history' | 'fallback' = hasHistory ? 'history' : 'fallback';
    return {
        prompt: Ai.Prompt.fromMessages([...(options?.system === undefined ? [] : [Ai.Prompt.systemMessage({ content: options.system })]), ...hydrated.map(({ message }) => message)]),
        messages,
        source,
        skippedAttachments: hydrated.flatMap(({ skipped }) => skipped),
    };
});

const hydrateChat = Effect.fn('Bridge.hydrateChat')(function* (thread: ChatThread.ChatThread, options?: Parameters<typeof hydratePrompt>[1]) {
    const hydrated = yield* hydratePrompt(thread, options);
    return { ...hydrated, chat: yield* Ai.Chat.fromPrompt(hydrated.prompt) };
});

const streamReply = Effect.fnUntraced(function* <Tools extends Record<string, Ai.Tool.Any>, Mode extends Ai.Response.ToolParametersMode = 'decoded', E = never, R = never, RPart = never>(
    thread: ChatThread.ChatThread,
    parts: Stream.Stream<Ai.Response.StreamPart<Tools, Mode>, E, R>,
    options?: ChatMarkdown.Options<RPart> & { readonly recipient?: string | undefined; readonly stopSignal?: Effect.Effect<void> | undefined },
) {
    const stateRef = yield* Ref.make<ReplyStreamState<Tools, Mode>>({
        approvalRequests: [],
        toolCalls: [],
        finishReason: Option.none(),
    });
    const rawDeltas = parts.pipe(
        Stream.tap((part: Ai.Response.StreamPart<Tools, Mode>) => Ref.update(stateRef, (state) => recordStreamPart(state, part))),
        Stream.filterMap((part: Ai.Response.StreamPart<Tools, Mode>) => (part.type === 'text-delta' ? Result.succeed(part.delta) : Result.failVoid)),
    );
    const { stopSignal, ...markdownOptions } = options ?? {};
    const markdown = yield* ChatMarkdown.stream(thread, stopSignal === undefined ? rawDeltas : Stream.interruptWhen(rawDeltas, stopSignal), markdownOptions);
    return { markdown, ...(yield* Ref.get(stateRef)) };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const approveButton = ChatInteraction.button('rasm_tool_approve', { label: 'Approve', style: 'primary', value: ApprovalPayload });
const rejectButton = ChatInteraction.button('rasm_tool_reject', { label: 'Reject', style: 'danger', value: ApprovalPayload });

const Approval = {
    Payload: ApprovalPayload,
    Decision: ApprovalDecision,
    approve: approveButton,
    reject: rejectButton,
    actions: (approvalId: string, labels?: { readonly approve?: string | undefined; readonly reject?: string | undefined }): readonly [ChatUi.Button, ChatUi.Button] => [
        approveButton.of({ approvalId }, labels?.approve === undefined ? undefined : { label: labels.approve }),
        rejectButton.of({ approvalId }, labels?.reject === undefined ? undefined : { label: labels.reject }),
    ],
    toPromptMessage: ({ approvalId, approved, reason }: ApprovalDecision): Ai.Prompt.ToolMessage => Ai.Prompt.toolMessage({ content: [Ai.Prompt.toolApprovalResponsePart({ approvalId, approved, ...(reason === undefined ? {} : { reason }) })] }),
    postRequest: Effect.fn('Bridge.Approval.postRequest')(function* (
        thread: ChatThread.ChatThread,
        request: Pick<Ai.Response.ToolApprovalRequestPart, 'approvalId' | 'toolCallId'> & {
            readonly toolName?: string | undefined;
            readonly summary?: string | undefined;
            readonly approveLabel?: string | undefined;
            readonly rejectLabel?: string | undefined;
            readonly editMessageId?: string | undefined;
            readonly editMarkdownPrefix?: string | undefined;
        },
    ) {
        const chat = yield* Chat.Chat;
        const descriptor = yield* chat.descriptor(thread.platform);
        const title = request.toolName === undefined ? `Tool call \`${request.toolCallId}\` requires approval.` : `Tool \`${request.toolName}\` (\`${request.toolCallId}\`) requires approval.`;
        const rendered = degradeContent(descriptor, { markdown: request.summary === undefined ? title : `${title}\n\n${request.summary}`, actions: Approval.actions(request.approvalId, { approve: request.approveLabel, reject: request.rejectLabel }) });
        const canEdit = request.editMessageId !== undefined && descriptor.capabilities.has('edit');
        const payload = { markdown: canEdit && request.editMarkdownPrefix !== undefined ? `${request.editMarkdownPrefix}\n\n${rendered.markdown}` : rendered.markdown, ...(rendered.actions === undefined ? {} : { actions: rendered.actions }) };
        const messageId = canEdit ? yield* chat.edit(thread, request.editMessageId, payload).pipe(Effect.as(request.editMessageId)) : (yield* chat.post(thread, payload)).id;
        return { messageId, degraded: rendered.degraded };
    }),
    group: <R = never>(onDecision: (decision: ApprovalDecision) => Effect.Effect<ChatInteraction.ClickReply, never, R>) => {
        const group = ChatInteraction.group(approveButton, rejectButton);
        const toDecision = (approved: boolean) => (click: ChatInteraction.Click<ApprovalPayload>) => onDecision({ approvalId: click.value.approvalId, approved, userId: click.userId, thread: click.thread, messageId: click.messageId });
        return { group, layer: group.toLayer({ [approveButton.id]: toDecision(true), [rejectButton.id]: toDecision(false) }) };
    },
};

const Bridge = { Approval, degradeContent, hydratePrompt, hydrateChat, streamReply };

// --- [EXPORTS] -------------------------------------------------------------------------

export { Bridge };
