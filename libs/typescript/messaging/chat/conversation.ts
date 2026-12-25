import { Array, ByteSize, Chunk, Data, Effect, Function, Option, Ref, Result, Schema, Stream, String, Struct, UndefinedOr } from 'effect';
import { Prompt, type Response, type Tool } from 'effect/ai';
import { Chat, ChatInteraction, ChatMarkdown, type ChatMessage, type ChatThread } from 'effect/chat';
import { degradeContent } from '#/degrade-content';

// --- [TYPES] ---------------------------------------------------------------------------

interface AttachmentPolicy {
    readonly maxSize: ByteSize.Input;
    readonly maxFiles?: number | undefined;
    readonly accept?: ((attachment: ChatMessage.Attachment) => boolean) | undefined;
}

const Approval = Schema.Struct({ approvalId: Schema.NonEmptyString });
const Decision = Schema.Struct({ ...Approval.fields, ...Struct.pick(Prompt.ToolApprovalResponsePart.fields, ['approved', 'reason']), ...Struct.pick(ChatInteraction.ModalSubmitted.fields, ['userId', 'thread', 'messageId']) });

class Conversation extends Data.Class<{ readonly thread: ChatThread.ChatThread }> {
    static readonly Decision = Decision;

    static readonly layerApprovals = <R = never>(onDecision: (decision: typeof Decision.Type, message: Prompt.ToolMessage) => Effect.Effect<unknown, never, R>, { rejection }: { readonly rejection?: { readonly title: string; readonly label: string; readonly placeholder?: string | undefined } | undefined } = {}) => {
        const decide = (approved: boolean, { approvalId }: typeof Approval.Type, { userId, thread, messageId }: Pick<typeof Decision.Type, 'userId' | 'thread'> & { readonly messageId: string | undefined }, reason?: string) => {
            const response = { approvalId, approved, ...(reason !== undefined && { reason }) };
            return onDecision({ ...response, userId, thread, ...(messageId !== undefined && { messageId }) }, Prompt.toolMessage({ content: [Prompt.toolApprovalResponsePart(response)] }));
        };
        const reasoned = ChatInteraction.modal('tool_rejection', { title: rejection?.title ?? reject.label, metadata: Approval, fields: { reason: ChatInteraction.textInput({ label: 'Reason', multiline: true, optional: true, ...rejection }) } });
        return ChatInteraction.group(approve, reject, reasoned).toLayer({
            [approve.id]: (click) => Effect.as(decide(true, click.value, click), ChatInteraction.ack),
            [reject.id]: Effect.fnUntraced(function* (click) {
                const { capabilities } = yield* Effect.orDie(Chat.Chat.use((chat) => chat.descriptor(click.thread.platform)));
                return rejection !== undefined && capabilities.has('modals') ? reasoned.open({ metadata: click.value }) : yield* Effect.as(decide(false, click.value, click), ChatInteraction.ack);
            }),
            [reasoned.id]: (submit) => Effect.as(decide(false, submit.metadata, submit, submit.values.reason), ChatInteraction.close),
        });
    };

    readPrompt({
        system,
        from,
        maxMessages = 50,
        includeOpener = true,
        fallbackMessages = [],
        attachments,
        formatUserMessage = ({ author: { id, name = id }, text }) => (String.isNonEmpty(name) ? `[${name}]: ${text}` : text),
    }: {
        readonly system?: string | undefined;
        readonly maxMessages?: number | undefined;
        readonly from?: string | undefined;
        readonly includeOpener?: boolean | undefined;
        readonly fallbackMessages?: readonly ChatMessage.ChatMessage[] | undefined;
        readonly attachments?: AttachmentPolicy | undefined;
        readonly formatUserMessage?: ((message: ChatMessage.ChatMessage) => string) | undefined;
    } = {}) {
        return Effect.gen({ self: this }, function* () {
            const { thread } = this;
            const chat = yield* Chat.Chat;
            const { capabilities } = yield* chat.descriptor(thread.platform);
            const [recent, opener] = yield* Effect.all(
                [capabilities.has('history') ? Effect.map(chat.history(thread, { direction: 'backward', from }).pipe(Stream.take(maxMessages), Stream.runCollect), Array.reverse) : Effect.succeed(fallbackMessages), includeOpener && capabilities.has('opener') ? chat.opener(thread) : Effect.succeedNone],
                { concurrency: 'unbounded' },
            );
            const messages = [...Array.fromOption(opener).filter((root) => !recent.some(({ id }) => id === root.id)), ...recent];
            const { maxBytes, chosen } = chooseAttachments(messages, attachments, capabilities.has('download'));
            const download = (attachment: ChatMessage.Attachment) =>
                Stream.mkUint8Array(chat.download(thread, attachment, { maxBytes })).pipe(
                    Effect.mapBoth({ onSuccess: (data) => Prompt.filePart({ mediaType: attachment.contentType ?? 'application/octet-stream', fileName: attachment.name, data }), onFailure: (error) => ({ attachment, reason: { _tag: 'Failed' as const, error } }) }),
                );
            const read = yield* Effect.forEach(chosen, (files) => Effect.partition(files, (file) => Effect.flatMap(Effect.fromResult(file), download), { concurrency: 'unbounded' }), { concurrency: 'unbounded' });
            const turns = Array.zipWith(messages, read, (message, [files]) => {
                const text = Prompt.textPart({ text: message.author.isSelf ? message.text : formatUserMessage(message) });
                return message.author.isSelf ? Prompt.assistantMessage({ content: [text] }) : Prompt.userMessage({ content: String.isEmpty(text.text) && files.length > 0 ? files : [text, ...files] });
            });
            return { prompt: Prompt.fromMessages([...Array.fromNullishOr(system).map((content) => Prompt.systemMessage({ content })), ...turns]), messages, skippedAttachments: read.flatMap(([, skipped]) => skipped) };
        }).pipe(Effect.withSpan('Conversation.readPrompt'));
    }

    reply<Tools extends Record<string, Tool.Any>, Mode extends Response.ToolParametersMode = 'decoded', E = never, R = never, RPart = never>(
        parts: Stream.Stream<Response.StreamPart<Tools, Mode>, E, R>,
        { stopSignal = Effect.never, ...options }: ChatMarkdown.Options<RPart> & { readonly recipient?: string | undefined; readonly stopSignal?: Effect.Effect<void> | undefined } = {},
    ) {
        return Effect.gen({ self: this }, function* () {
            const recorded = yield* Ref.make(Chunk.empty<Response.StreamPart<Tools, Mode>>());
            const deltas = parts.pipe(
                Stream.interruptWhen(stopSignal),
                Stream.tap((part) => Ref.update(recorded, Chunk.append(part))),
                Stream.filterMap((part) => (part.type === 'text-delta' ? Result.succeed(part.delta) : Result.failVoid)),
            );
            const markdown = yield* ChatMarkdown.stream(this.thread, deltas, options);
            const said = Chunk.toReadonlyArray(yield* Ref.get(recorded));
            const toolCalls = said.filter((part) => part.type === 'tool-call');
            return {
                markdown,
                prompt: Prompt.fromResponseParts(said),
                toolCalls,
                approvalRequests: said.filter((part) => part.type === 'tool-approval-request').map(({ approvalId, toolCallId }) => ({ approvalId, toolCallId, toolName: toolCalls.find(({ id }) => id === toolCallId)?.name })),
                finishReason: Array.findLast(said, (part) => part.type === 'finish').pipe(Option.map(({ reason }) => reason)),
            };
        }).pipe(Effect.withSpan('Conversation.reply'));
    }

    requestApproval({
        approvalId,
        toolCallId,
        toolName,
        summary,
        labels,
        ...request
    }: Pick<Response.ToolApprovalRequestPart, 'approvalId' | 'toolCallId'> & {
        readonly toolName?: string | undefined;
        readonly summary?: string | undefined;
        readonly labels?: { readonly approve?: string | undefined; readonly reject?: string | undefined } | undefined;
        readonly edit?: Pick<ChatMarkdown.Part, 'messageId' | 'markdown'> | undefined;
    }) {
        return Effect.gen({ self: this }, function* () {
            const chat = yield* Chat.Chat;
            const descriptor = yield* chat.descriptor(this.thread.platform);
            const edit = descriptor.capabilities.has('edit') ? request.edit : undefined;
            const subject = toolName === undefined ? `Tool call \`${toolCallId}\`` : `Tool \`${toolName}\` (\`${toolCallId}\`)`;
            const { content, degraded } = degradeContent(descriptor, {
                markdown: Array.getSomes([Option.fromUndefinedOr(edit?.markdown), Option.some(`${subject} requires approval.`), Option.fromUndefinedOr(summary)]).join('\n\n'),
                actions: [approve.of({ approvalId }, { label: labels?.approve }), reject.of({ approvalId }, { label: labels?.reject })],
            });
            const messageId = yield* UndefinedOr.match(edit, { onUndefined: () => Effect.map(chat.post(this.thread, content), ({ id }) => id), onDefined: (part) => Effect.as(chat.edit(this.thread, part.messageId, content), part.messageId) });
            return { messageId, degraded };
        }).pipe(Effect.withSpan('Conversation.requestApproval'));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const chooseAttachments = (messages: readonly ChatMessage.ChatMessage[], policy: AttachmentPolicy | undefined, canDownload: boolean) => {
    const { maxSize, maxFiles = Infinity, accept = Function.constTrue } = policy ?? { maxSize: 0 };
    const maxBytes = ByteSize.toNumberUnsafe(ByteSize.fromInputUnsafe(maxSize));
    const choose = (left: number, attachment: ChatMessage.Attachment) => {
        const refusals = [
            [!canDownload, 'Unsupported'],
            [!accept(attachment), 'Filtered'],
            [(attachment.size ?? 0) > maxBytes, 'TooLarge'],
            [left <= 0, 'OverLimit'],
        ] as const;
        const refusal = Array.findFirst(refusals, ([isRefused]) => isRefused).pipe(Option.map(([, _tag]) => ({ attachment, reason: { _tag } })));
        return [Option.isSome(refusal) ? left : left - 1, Result.flip(Result.fromOption(refusal, () => attachment))] as const;
    };
    const [, latestFirst] = Array.mapAccum(messages.toReversed(), maxFiles, (left, { author, attachments }) => Array.mapAccum(policy === undefined || author.isSelf ? [] : attachments, left, choose));
    return { maxBytes, chosen: latestFirst.toReversed() };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const approve = ChatInteraction.button('tool_approve', { label: 'Approve', style: 'primary', value: Approval });
const reject = ChatInteraction.button('tool_reject', { label: 'Reject', style: 'danger', value: Approval });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Conversation };
