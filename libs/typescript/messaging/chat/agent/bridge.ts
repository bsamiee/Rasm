import { Array, Effect, Match, Option, Ref, Result, Schema, Stream, String } from 'effect';
import { Prompt, type Response, type Tool } from 'effect/ai';
import { Chat, type ChatAdapter, type ChatError, ChatInteraction, ChatMarkdown, type ChatMessage, ChatThread, type ChatUi } from 'effect/chat';

// --- [TYPES] ---------------------------------------------------------------------------

interface AttachmentHydrationOptions {
    readonly maxBytes: number;
    readonly maxFiles?: number | undefined;
    readonly accept?: ((attachment: ChatMessage.Attachment) => boolean) | undefined;
}

interface HydratePromptOptions {
    readonly system?: string | undefined;
    readonly maxMessages?: number | undefined;
    readonly from?: string | undefined;
    readonly includeOpener?: boolean | undefined;
    readonly fallbackMessages?: readonly ChatMessage.ChatMessage[] | undefined;
    readonly attachments?: AttachmentHydrationOptions | undefined;
    readonly formatUserMessage?: ((message: ChatMessage.ChatMessage) => string) | undefined;
}

interface HydratedPrompt {
    readonly prompt: Prompt.Prompt;
    readonly messages: readonly ChatMessage.ChatMessage[];
    readonly source: 'history' | 'fallback';
    readonly skippedAttachments: readonly { readonly attachment: ChatMessage.Attachment; readonly reason: string }[];
}

interface StreamReplyOptions<R = never> extends ChatMarkdown.Options<R> {
    readonly recipient?: string | undefined;
    readonly stopSignal?: Effect.Effect<void> | undefined;
}

interface StreamReplyResult<Tools extends Record<string, Tool.Any> = Record<string, Tool.Any>, Mode extends Response.ToolParametersMode = 'decoded'> {
    readonly markdown: ChatMarkdown.Result;
    readonly approvalRequests: readonly Response.ToolApprovalRequestPart[];
    readonly toolCalls: readonly Response.ToolCallParts<Tools, Mode>[];
    readonly finishReason: Option.Option<Response.FinishReason>;
}

interface DegradableContent {
    readonly markdown: string;
    readonly replyTo?: ChatMessage.ReplyTo | undefined;
    readonly files?: readonly ChatAdapter.File[] | undefined;
    readonly actions?: readonly ChatUi.Action[] | undefined;
}

interface DegradedContent {
    readonly markdown: string;
    readonly replyTo: ChatMessage.ReplyTo | undefined;
    readonly files: readonly ChatAdapter.File[] | undefined;
    readonly actions: readonly ChatUi.Action[] | undefined;
    readonly degraded: readonly ChatError.Capability[];
}

interface ToolApprovalRequestView {
    readonly approvalId: string;
    readonly toolCallId: string;
    readonly toolName?: string | undefined;
    readonly summary?: string | undefined;
    readonly approveLabel?: string | undefined;
    readonly rejectLabel?: string | undefined;
    readonly editMessageId?: string | undefined;
    readonly editMarkdownPrefix?: string | undefined;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const DEFAULT_HISTORY_LIMIT = 50;

// --- [MODELS] --------------------------------------------------------------------------

class ToolApprovalPayload extends Schema.Opaque<ToolApprovalPayload>()(
    Schema.Struct({
        approvalId: Schema.NonEmptyString,
    }),
) {}

class ToolApprovalDecision extends Schema.Opaque<ToolApprovalDecision>()(
    Schema.Struct({
        approvalId: Schema.NonEmptyString,
        approved: Schema.Boolean,
        userId: Schema.String,
        thread: ChatThread.ChatThread,
        messageId: Schema.String,
        reason: Schema.optionalKey(Schema.String),
    }),
) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const defaultUserMessageText = (message: ChatMessage.ChatMessage): string => {
    const label = message.author.name ?? message.author.id;
    return String.isNonEmpty(label) ? `[${label}]: ${message.text}` : message.text;
};

const renderActionFallback = (action: ChatUi.Action): string =>
    Match.valueTags(action, {
        LinkButton: ({ label, url }) => `- [${label}](${url})`,
        Button: ({ label }) => `- ${label}`,
        Select: ({ placeholder, options }) => {
            const heading = placeholder ?? 'Options';
            return `- ${heading}: ${options.map((option) => option.label).join(', ')}`;
        },
    });

const degradeContent = (descriptor: ChatAdapter.Descriptor, content: DegradableContent): DegradedContent => {
    const { capabilities, limits } = descriptor;
    const degraded: ChatError.Capability[] = [];
    const replyTo = content.replyTo !== undefined && capabilities.has('replyTo') ? content.replyTo : undefined;
    if (content.replyTo !== undefined && replyTo === undefined) {
        degraded.push('replyTo');
    }
    const files = content.files !== undefined && content.files.length > 0 && capabilities.has('files') ? content.files : undefined;
    const droppedFiles = content.files !== undefined && content.files.length > 0 && files === undefined ? content.files : [];
    if (droppedFiles.length > 0) {
        degraded.push('files');
    }
    const incomingActions = content.actions ?? [];
    const keptActions: ChatUi.Action[] = [];
    const droppedActions: ChatUi.Action[] = [];
    const maxActions = limits.actionsPerMessage ?? 0;
    const recordAction = (action: ChatUi.Action) => {
        const supported = action._tag === 'Select' ? capabilities.has('selects') : capabilities.has('buttons');
        if (supported && keptActions.length < maxActions) {
            keptActions.push(action);
            return;
        }
        droppedActions.push(action);
        const missing: ChatError.Capability = action._tag === 'Select' ? 'selects' : 'buttons';
        if (!degraded.includes(missing)) {
            degraded.push(missing);
        }
    };
    incomingActions.forEach(recordAction);
    const notes = [...(droppedFiles.length > 0 ? [`Attachments unavailable on ${descriptor.platform}: ${droppedFiles.map((file) => file.name).join(', ')}`] : []), ...droppedActions.map(renderActionFallback)];
    const markdown = notes.length === 0 ? content.markdown : [content.markdown, notes.join('\n')].filter(String.isNonEmpty).join('\n\n');
    return {
        markdown,
        replyTo,
        files,
        actions: keptActions.length > 0 ? keptActions : undefined,
        degraded,
    };
};

const downloadAttachmentPart = (
    chat: Chat.Chat['Service'],
    thread: ChatThread.ChatThread,
    attachment: ChatMessage.Attachment,
    options: {
        readonly canDownload: boolean;
        readonly config: AttachmentHydrationOptions;
        readonly remainingBudget: Ref.Ref<number>;
        readonly skipped: { readonly attachment: ChatMessage.Attachment; readonly reason: string }[];
    },
): Effect.Effect<Result.Result<Prompt.FilePart, void>> =>
    Effect.gen(function* () {
        if (!options.canDownload) {
            options.skipped.push({ attachment, reason: 'download_unsupported' });
            return Result.failVoid;
        }
        if (options.config.accept !== undefined && !options.config.accept(attachment)) {
            options.skipped.push({ attachment, reason: 'filtered' });
            return Result.failVoid;
        }
        if (attachment.size !== undefined && attachment.size > options.config.maxBytes) {
            options.skipped.push({ attachment, reason: 'too_large' });
            return Result.failVoid;
        }
        const allowed = yield* Ref.modify(options.remainingBudget, (left) => (left <= 0 ? [false, 0] : [true, left - 1]));
        if (!allowed) {
            options.skipped.push({ attachment, reason: 'max_files_exceeded' });
            return Result.failVoid;
        }
        return yield* chat.download(thread, attachment, { maxBytes: options.config.maxBytes }).pipe(
            Stream.mkUint8Array,
            Effect.map((data) =>
                Result.succeed(
                    Prompt.filePart({
                        mediaType: attachment.contentType ?? 'application/octet-stream',
                        ...(attachment.name === undefined ? {} : { fileName: attachment.name }),
                        data,
                    }),
                ),
            ),
            Effect.catch((error) =>
                Effect.sync(() => {
                    options.skipped.push({ attachment, reason: error.reason._tag });
                    return Result.failVoid;
                }),
            ),
        );
    });

const hydratePrompt = Effect.fn('Bridge.hydratePrompt')(function* (thread: ChatThread.ChatThread, options?: HydratePromptOptions): Effect.fn.Return<HydratedPrompt, ChatError.ChatError, Chat.Chat> {
    const chat = yield* Chat.Chat;
    const descriptor = yield* chat.descriptor(thread.platform);
    const maxMessages = options?.maxMessages ?? DEFAULT_HISTORY_LIMIT;
    const includeOpener = options?.includeOpener ?? true;
    const hasHistory = descriptor.capabilities.has('history');
    const collected = hasHistory ? Array.reverse(yield* chat.history(thread, { direction: 'backward', from: options?.from }).pipe(Stream.take(maxMessages), Stream.runCollect)) : [...(options?.fallbackMessages ?? [])];
    const opener = includeOpener && descriptor.capabilities.has('opener') ? yield* chat.opener(thread) : Option.none<ChatMessage.ChatMessage>();
    const messages = Option.match(opener, {
        onNone: () => collected,
        onSome: (root) => (collected.some((entry) => entry.id === root.id) ? collected : [root, ...collected]),
    });
    const skippedAttachments: { readonly attachment: ChatMessage.Attachment; readonly reason: string }[] = [];
    const attachmentOptions = options?.attachments;
    const canDownload = attachmentOptions !== undefined && descriptor.capabilities.has('download');
    const remainingBudget = yield* Ref.make(attachmentOptions?.maxFiles ?? Number.POSITIVE_INFINITY);
    const formatUser = options?.formatUserMessage ?? defaultUserMessageText;
    const promptMessages: Prompt.Message[] = options?.system === undefined ? [] : [Prompt.systemMessage({ content: options.system })];
    for (const message of messages) {
        if (message.author.isSelf) {
            promptMessages.push(Prompt.assistantMessage({ content: [Prompt.textPart({ text: message.text })] }));
        } else {
            const files =
                attachmentOptions === undefined
                    ? []
                    : yield* Effect.filterMapEffect(message.attachments, (attachment) =>
                          downloadAttachmentPart(chat, thread, attachment, {
                              canDownload,
                              config: attachmentOptions,
                              remainingBudget,
                              skipped: skippedAttachments,
                          }),
                      );
            const text = formatUser(message);
            const parts: (Prompt.TextPart | Prompt.FilePart)[] = [...(String.isNonEmpty(text) || files.length === 0 ? [Prompt.textPart({ text })] : []), ...files];
            promptMessages.push(Prompt.userMessage({ content: parts }));
        }
    }
    return {
        prompt: Prompt.fromMessages(promptMessages),
        messages,
        source: hasHistory ? 'history' : 'fallback',
        skippedAttachments,
    };
});

const streamReply = <Tools extends Record<string, Tool.Any>, Mode extends Response.ToolParametersMode = 'decoded', E = never, R = never, RPart = never>(
    thread: ChatThread.ChatThread,
    parts: Stream.Stream<Response.StreamPart<Tools, Mode>, E, R>,
    options?: StreamReplyOptions<RPart>,
): Effect.Effect<StreamReplyResult<Tools, Mode>, ChatMarkdown.ChatMarkdownError<E>, Chat.Chat | ChatAdapter.Registry | R | RPart> =>
    Effect.gen(function* () {
        const approvalsRef = yield* Ref.make<readonly Response.ToolApprovalRequestPart[]>([]);
        const toolCallsRef = yield* Ref.make<readonly Response.ToolCallParts<Tools, Mode>[]>([]);
        const finishRef = yield* Ref.make<Option.Option<Response.FinishReason>>(Option.none());
        const recordPart = (part: Response.StreamPart<Tools, Mode>) => {
            if (part.type === 'tool-approval-request') {
                return Ref.update(approvalsRef, (existing) => [...existing, part]);
            }
            if (part.type === 'tool-call') {
                return Ref.update(toolCallsRef, (existing) => [...existing, part]);
            }
            if (part.type === 'finish') {
                return Ref.set(finishRef, Option.some(part.reason));
            }
            return Effect.void;
        };
        const rawDeltas = parts.pipe(
            Stream.tap(recordPart),
            Stream.filterMap((part) => (part.type === 'text-delta' ? Result.succeed(part.delta) : Result.failVoid)),
        );
        const deltas = options?.stopSignal === undefined ? rawDeltas : Stream.interruptWhen(rawDeltas, options.stopSignal);
        const { stopSignal: _stopSignal, ...markdownOptions } = options ?? {};
        const markdown = yield* ChatMarkdown.stream(thread, deltas, markdownOptions);
        const [approvalRequests, toolCalls, finishReason] = yield* Effect.all([Ref.get(approvalsRef), Ref.get(toolCallsRef), Ref.get(finishRef)]);
        return { markdown, approvalRequests, toolCalls, finishReason };
    });

// --- [COMPOSITION] ---------------------------------------------------------------------

const approveButton = ChatInteraction.button('rasm_tool_approve', {
    label: 'Approve',
    style: 'primary',
    value: ToolApprovalPayload,
});

const rejectButton = ChatInteraction.button('rasm_tool_reject', {
    label: 'Reject',
    style: 'danger',
    value: ToolApprovalPayload,
});

const ToolApproval = {
    approve: approveButton,
    reject: rejectButton,
    actions: (approvalId: string, labels?: { readonly approve?: string | undefined; readonly reject?: string | undefined }): readonly [ChatUi.Button, ChatUi.Button] => [
        approveButton.of({ approvalId }, labels?.approve === undefined ? undefined : { label: labels.approve }),
        rejectButton.of({ approvalId }, labels?.reject === undefined ? undefined : { label: labels.reject }),
    ],
    toPromptMessage: (decision: ToolApprovalDecision): Prompt.ToolMessage =>
        Prompt.toolMessage({
            content: [
                Prompt.toolApprovalResponsePart({
                    approvalId: decision.approvalId,
                    approved: decision.approved,
                    ...(decision.reason === undefined ? {} : { reason: decision.reason }),
                }),
            ],
        }),
    postRequest: Effect.fn('ToolApproval.postRequest')(function* (thread: ChatThread.ChatThread, request: ToolApprovalRequestView) {
        const chat = yield* Chat.Chat;
        const descriptor = yield* chat.descriptor(thread.platform);
        const title = request.toolName === undefined ? `Tool call \`${request.toolCallId}\` requires approval.` : `Tool \`${request.toolName}\` (\`${request.toolCallId}\`) requires approval.`;
        const body = request.summary === undefined ? title : `${title}\n\n${request.summary}`;
        const actions = ToolApproval.actions(request.approvalId, { approve: request.approveLabel, reject: request.rejectLabel });
        const rendered = degradeContent(descriptor, { markdown: body, actions });
        if (request.editMessageId !== undefined && descriptor.capabilities.has('edit')) {
            const combined = request.editMarkdownPrefix === undefined ? rendered.markdown : `${request.editMarkdownPrefix}\n\n${rendered.markdown}`;
            yield* chat.edit(thread, request.editMessageId, {
                markdown: combined,
                ...(rendered.actions === undefined ? {} : { actions: rendered.actions }),
            });
            return { messageId: request.editMessageId, degraded: rendered.degraded };
        }
        const posted = yield* chat.post(thread, {
            markdown: rendered.markdown,
            ...(rendered.actions === undefined ? {} : { actions: rendered.actions }),
        });
        return { messageId: posted.id, degraded: rendered.degraded };
    }),
    group: <R = never>(onDecision: (decision: ToolApprovalDecision) => Effect.Effect<ChatInteraction.ClickReply, never, R>) => {
        const group = ChatInteraction.group(approveButton, rejectButton);
        const toDecision = (approved: boolean) => (click: ChatInteraction.Click<ToolApprovalPayload>) =>
            onDecision({
                approvalId: click.value.approvalId,
                approved,
                userId: click.userId,
                thread: click.thread,
                messageId: click.messageId,
            });
        return {
            group,
            layer: group.toLayer({
                rasm_tool_approve: toDecision(true),
                rasm_tool_reject: toDecision(false),
            }),
        };
    },
};

const Bridge = {
    hydratePrompt,
    streamReply,
    degradeContent,
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Bridge, ToolApproval, ToolApprovalDecision, ToolApprovalPayload, type AttachmentHydrationOptions, type DegradableContent, type DegradedContent, type HydratedPrompt, type HydratePromptOptions, type StreamReplyOptions, type StreamReplyResult, type ToolApprovalRequestView };
