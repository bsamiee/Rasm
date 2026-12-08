import { Array, Effect, Function, Match, Option, Ref, Result, Schema, Stream, String, Struct } from 'effect';
import { Prompt, type Response, type Tool } from 'effect/ai';
import { Chat, type ChatAdapter, type ChatError, ChatInteraction, ChatMarkdown, type ChatMessage, type ChatThread, type ChatUi } from 'effect/chat';

// --- [TYPES] ---------------------------------------------------------------------------

interface Skipped {
    readonly attachment: ChatMessage.Attachment;
    readonly reason: string;
}

// --- [MODELS] --------------------------------------------------------------------------

class Payload extends Schema.Opaque<Payload>()(Schema.Struct({ approvalId: Schema.NonEmptyString })) {}

class Decision extends Schema.Opaque<Decision>()(
    Schema.Struct({
        ...Payload.fields,
        approved: Prompt.ToolApprovalResponsePart.fields.approved,
        ...Struct.pick(ChatInteraction.ButtonClicked.fields, ['userId', 'thread', 'messageId']),
        reason: Schema.optionalKey(Schema.String),
    }),
) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const degradeContent = ({ capabilities, limits, platform }: ChatAdapter.Descriptor, content: { readonly markdown: string; readonly replyTo?: ChatMessage.ReplyTo | undefined; readonly files?: readonly ChatAdapter.File[] | undefined; readonly actions?: readonly ChatUi.Action[] | undefined }) => {
    const replyTo = content.replyTo !== undefined && capabilities.has('replyTo') ? content.replyTo : undefined;
    const files = content.files !== undefined && content.files.length > 0 && capabilities.has('files') ? content.files : undefined;
    const droppedFiles = content.files !== undefined && files === undefined ? content.files : [];
    const [, classified] = Array.mapAccum(content.actions ?? [], 0, (count, action): readonly [number, Result.Result<ChatUi.Action, { readonly action: ChatUi.Action; readonly capability: ChatError.Capability }>] => {
        const capability: ChatError.Capability = action._tag === 'Select' ? 'selects' : 'buttons';
        return capabilities.has(capability) && count < (limits.actionsPerMessage ?? 0) ? [count + 1, Result.succeed(action)] : [count, Result.fail({ action, capability })];
    });
    const [kept, droppedItems] = Array.partition(classified, Function.identity);
    const notes = [
        ...(droppedFiles.length > 0 ? [`Attachments unavailable on ${platform}: ${droppedFiles.map(({ name }) => name).join(', ')}`] : []),
        ...droppedItems.map(({ action }) =>
            Match.valueTags(action, {
                LinkButton: ({ label, url }) => `- [${label}](${url})`,
                Button: ({ label }) => `- ${label}`,
                Select: ({ placeholder, options }) => `- ${placeholder ?? 'Options'}: ${options.map(({ label }) => label).join(', ')}`,
            }),
        ),
    ];
    return {
        markdown: notes.length === 0 ? content.markdown : [content.markdown, notes.join('\n')].filter(String.isNonEmpty).join('\n\n'),
        replyTo,
        files,
        actions: kept.length > 0 ? kept : undefined,
        degraded: [...(content.replyTo !== undefined && replyTo === undefined ? (['replyTo'] as const) : []), ...(droppedFiles.length > 0 ? (['files'] as const) : []), ...Array.dedupe(droppedItems.map(({ capability }) => capability))],
    };
};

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
    const budget = yield* Ref.make(options?.attachments?.maxFiles ?? Number.POSITIVE_INFINITY);
    const formatUser = options?.formatUserMessage ?? (({ author, text }: ChatMessage.ChatMessage) => (String.isNonEmpty(author.name ?? author.id) ? `[${author.name ?? author.id}]: ${text}` : text));
    const hydrateFile = Option.fromUndefinedOr(options?.attachments).pipe(
        Option.map(
            (config) => (attachment: ChatMessage.Attachment) =>
                Effect.succeed(attachment).pipe(
                    Effect.filterOrFail(
                        () => descriptor.capabilities.has('download'),
                        () => 'download_unsupported',
                    ),
                    Effect.filterOrFail(
                        () => config.accept?.(attachment) !== false,
                        () => 'filtered',
                    ),
                    Effect.filterOrFail(
                        ({ size }) => size === undefined || size <= config.maxBytes,
                        () => 'too_large',
                    ),
                    Effect.andThen(Ref.getAndUpdate(budget, (left) => Math.max(left - 1, 0))),
                    Effect.filterOrFail(
                        (left) => left > 0,
                        () => 'max_files_exceeded',
                    ),
                    Effect.andThen(() =>
                        chat.download(thread, attachment, { maxBytes: config.maxBytes }).pipe(
                            Stream.mkUint8Array,
                            Effect.mapError((error) => error.reason._tag),
                        ),
                    ),
                    Effect.mapBoth({
                        onSuccess: (data) => Prompt.filePart({ mediaType: attachment.contentType ?? 'application/octet-stream', ...(attachment.name === undefined ? {} : { fileName: attachment.name }), data }),
                        onFailure: (reason): Skipped => ({ attachment, reason }),
                    }),
                ),
        ),
    );
    const hydrated = yield* Effect.forEach(messages, (message): Effect.Effect<{ readonly message: Prompt.Message; readonly skipped: readonly Skipped[] }> =>
        message.author.isSelf
            ? Effect.succeed({ message: Prompt.assistantMessage({ content: [Prompt.textPart({ text: message.text })] }), skipped: Array.empty<Skipped>() })
            : Option.match(hydrateFile, {
                  onNone: () => Effect.succeed<[Prompt.FilePart[], Skipped[]]>([[], []]),
                  onSome: (hydrate) => Effect.partition(message.attachments, hydrate),
              }).pipe(
                  Effect.map(([files, skipped]) => {
                      const text = formatUser(message);
                      return { message: Prompt.userMessage({ content: [...(String.isNonEmpty(text) || files.length === 0 ? [Prompt.textPart({ text })] : []), ...files] }), skipped };
                  }),
              ),
    );
    return {
        prompt: Prompt.fromMessages([...(options?.system === undefined ? [] : [Prompt.systemMessage({ content: options.system })]), ...hydrated.map(({ message }) => message)]),
        messages,
        source: hasHistory ? ('history' as const) : ('fallback' as const),
        skippedAttachments: hydrated.flatMap(({ skipped }) => skipped),
    };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const approve = ChatInteraction.button('rasm_tool_approve', { label: 'Approve', style: 'primary', value: Payload });
const reject = ChatInteraction.button('rasm_tool_reject', { label: 'Reject', style: 'danger', value: Payload });

const Approval = {
    Payload,
    Decision,
    approve,
    reject,
    actions: (approvalId: string, labels?: { readonly approve?: string | undefined; readonly reject?: string | undefined }): readonly [ChatUi.Button, ChatUi.Button] => [
        approve.of({ approvalId }, labels?.approve === undefined ? undefined : { label: labels.approve }),
        reject.of({ approvalId }, labels?.reject === undefined ? undefined : { label: labels.reject }),
    ],
    toPromptMessage: ({ approvalId, approved, reason }: Decision): Prompt.ToolMessage => Prompt.toolMessage({ content: [Prompt.toolApprovalResponsePart({ approvalId, approved, ...(reason === undefined ? {} : { reason }) })] }),
    postRequest: Effect.fn('Bridge.Approval.postRequest')(function* (
        thread: ChatThread.ChatThread,
        request: Pick<Response.ToolApprovalRequestPart, 'approvalId' | 'toolCallId'> & {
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
    group: <R = never>(onDecision: (decision: Decision) => Effect.Effect<ChatInteraction.ClickReply, never, R>) => {
        const group = ChatInteraction.group(approve, reject);
        const toDecision = (approved: boolean) => (click: ChatInteraction.Click<Payload>) => onDecision({ approvalId: click.value.approvalId, approved, userId: click.userId, thread: click.thread, messageId: click.messageId });
        return { group, layer: group.toLayer({ [approve.id]: toDecision(true), [reject.id]: toDecision(false) }) };
    },
};

const Bridge = {
    Approval,
    degradeContent,
    hydratePrompt,
    streamReply: Effect.fnUntraced(function* <Tools extends Record<string, Tool.Any>, Mode extends Response.ToolParametersMode = 'decoded', E = never, R = never, RPart = never>(
        thread: ChatThread.ChatThread,
        parts: Stream.Stream<Response.StreamPart<Tools, Mode>, E, R>,
        options?: ChatMarkdown.Options<RPart> & { readonly recipient?: string | undefined; readonly stopSignal?: Effect.Effect<void> | undefined },
    ) {
        const recorded = yield* Ref.make(Array.empty<Response.StreamPart<Tools, Mode>>());
        const deltas = parts.pipe(Stream.filterMapEffect((part: Response.StreamPart<Tools, Mode>) => (part.type === 'text-delta' ? Effect.succeed(Result.succeed(part.delta)) : Ref.update(recorded, Array.append(part)).pipe(Effect.as(Result.failVoid)))));
        const { stopSignal, ...markdownOptions } = options ?? {};
        const markdown = yield* ChatMarkdown.stream(thread, stopSignal === undefined ? deltas : Stream.interruptWhen(deltas, stopSignal), markdownOptions);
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

export { Bridge };
