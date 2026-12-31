import { Array, ByteSize, Chunk, Data, Effect, Function, HashSet, Option, Predicate, Ref, Result, Schema, Stream, String, Struct, UndefinedOr } from 'effect';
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

    static readonly approvalActions = (approvalId: string, labels: { readonly approve?: string | undefined; readonly reject?: string | undefined } = {}) => [approve.of({ approvalId }, { label: labels.approve }), reject.of({ approvalId }, { label: labels.reject })] as const;

    static readonly layerApprovals = <R = never>(onDecision: (decision: typeof Decision.Type, message: Prompt.ToolMessage) => Effect.Effect<unknown, never, R>, { rejection }: { readonly rejection?: { readonly title: string; readonly label: string; readonly placeholder?: string | undefined } | undefined } = {}) => {
        const rejectionModal = ChatInteraction.modal('tool_rejection', { title: rejection?.title ?? reject.label, metadata: Approval, fields: { reason: ChatInteraction.textInput({ label: 'Reason', multiline: true, optional: true, ...rejection }) } });
        const answers = ChatInteraction.group(approve, reject, rejectionModal);
        return answers.toLayer(
            Effect.gen(function* () {
                const [scope, decided] = yield* Effect.all([Effect.scope, Ref.make(HashSet.empty<string>())]);
                const decide = Effect.fnUntraced(function* (approved: boolean, { approvalId }: typeof Approval.Type, { userId, thread, messageId }: Pick<typeof Decision.Type, 'userId' | 'thread'> & { readonly messageId: string | undefined }, reason?: string) {
                    const response = { approvalId, approved, ...(reason !== undefined && { reason }) };
                    const isFirst = yield* Ref.modify(decided, (ids) => [!HashSet.has(ids, approvalId), HashSet.add(ids, approvalId)]);
                    yield* isFirst
                        ? Effect.suspend(() => onDecision({ ...response, userId, thread, ...(messageId !== undefined && { messageId }) }, Prompt.toolMessage({ content: [Prompt.toolApprovalResponsePart(response)] }))).pipe(
                              Effect.onError(() => Ref.update(decided, HashSet.remove(approvalId))),
                              Effect.ignoreCause({ log: 'Error', message: 'Tool decision not worked' }),
                              Effect.forkIn(scope, { startImmediately: true }),
                          )
                        : Effect.void;
                });
                return answers.of({
                    [approve.id]: (click) => Effect.as(decide(true, click.value, click), ChatInteraction.ack),
                    [reject.id]: Effect.fnUntraced(function* (click) {
                        const { capabilities } = yield* Effect.orDie(Chat.Chat.use((chat) => chat.descriptor(click.thread.platform)));
                        return rejection !== undefined && capabilities.has('modals') ? rejectionModal.open({ metadata: click.value }) : yield* Effect.as(decide(false, click.value, click), ChatInteraction.ack);
                    }),
                    [rejectionModal.id]: (submit) => Effect.as(decide(false, submit.metadata, submit, submit.values.reason), ChatInteraction.close),
                });
            }),
        );
    };

    readPrompt({
        system,
        maxMessages = 50,
        from,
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
            const { maxBytes, choices } = chooseAttachments(messages, attachments, capabilities.has('download'));
            const download = (attachment: ChatMessage.Attachment) =>
                Stream.mkUint8Array(chat.download(thread, attachment, { maxBytes })).pipe(
                    Effect.mapBoth({ onSuccess: (data) => Prompt.filePart({ mediaType: attachment.contentType ?? 'application/octet-stream', fileName: attachment.name, data }), onFailure: (error) => ({ attachment, reason: { _tag: 'Failed' as const, error } }) }),
                );
            const downloads = yield* Effect.forEach(choices, (files) => Effect.partition(files, (file) => Effect.flatMap(Effect.fromResult(file), download), { concurrency: 'unbounded' }), { concurrency: 'unbounded' });
            const turns = Array.zipWith(messages, downloads, (message, [files]) => {
                const { isSelf } = message.author;
                const text = [isSelf ? message.text : formatUserMessage(message)].filter(String.hasNonWhitespace).map((line) => Prompt.textPart({ text: line }));
                return isSelf ? Prompt.assistantMessage({ content: text }) : Prompt.userMessage({ content: [...text, ...files] });
            });
            return { prompt: Prompt.fromMessages([...Array.fromNullishOr(system).map((content) => Prompt.systemMessage({ content })), ...turns.filter(({ content }) => content.length > 0)]), messages, skippedAttachments: downloads.flatMap(([, skipped]) => skipped) };
        }).pipe(Effect.withSpan('Conversation.readPrompt'));
    }

    reply<Tools extends Record<string, Tool.Any>, Mode extends Response.ToolParametersMode = 'decoded', E = never, R = never, RPart = never>(
        parts: Stream.Stream<Response.StreamPart<Tools, Mode>, E, R>,
        { stopSignal = Effect.never, ...options }: NonNullable<Parameters<typeof ChatMarkdown.stream<E, R, RPart>>[2]> & { readonly stopSignal?: Effect.Effect<void> | undefined } = {},
    ) {
        return Effect.gen({ self: this }, function* () {
            const streamedParts = yield* Ref.make(Chunk.empty<Response.StreamPart<Tools, Mode>>());
            const deltas = parts.pipe(
                Stream.interruptWhen(stopSignal),
                Stream.tap((part) => Ref.update(streamedParts, Chunk.append(part))),
                Stream.filterMap((part) => (part.type === 'text-delta' ? Result.succeed(part.delta) : Result.failVoid)),
            );
            const markdown = yield* ChatMarkdown.stream(this.thread, deltas, options);
            const responseParts = Chunk.toReadonlyArray(yield* Ref.get(streamedParts));
            const toolCalls = responseParts.filter((part) => part.type === 'tool-call');
            const byId = Map.groupBy(toolCalls, Struct.get('id'));
            return {
                markdown,
                prompt: Prompt.fromResponseParts(responseParts),
                toolCalls,
                approvalRequests: responseParts.filter((part) => part.type === 'tool-approval-request').map((part) => ({ ...part, toolName: byId.get(part.toolCallId)?.[0]?.name })),
                finishReason: Array.findLast(responseParts, (part) => part.type === 'finish').pipe(Option.map(({ reason }) => reason)),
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
    }: Pick<Response.ToolApprovalRequestPart, 'approvalId' | 'toolCallId'> & { readonly toolName?: string | undefined; readonly summary?: string | undefined; readonly labels?: Parameters<typeof Conversation.approvalActions>[1]; readonly edit?: Pick<ChatMarkdown.Part, 'messageId' | 'markdown'> | undefined }) {
        return Effect.gen({ self: this }, function* () {
            const chat = yield* Chat.Chat;
            const descriptor = yield* chat.descriptor(this.thread.platform);
            const edit = descriptor.capabilities.has('edit') ? request.edit : undefined;
            const subject = UndefinedOr.match(toolName, { onUndefined: () => `Tool call \`${toolCallId}\``, onDefined: (name) => `Tool \`${name}\` (\`${toolCallId}\`)` });
            const { content, degraded } = degradeContent(descriptor, { markdown: [edit?.markdown, `${subject} requires approval.`, summary].filter(Predicate.isNotUndefined).join('\n\n'), actions: Conversation.approvalActions(approvalId, labels) });
            const messageId = yield* UndefinedOr.match(edit, { onUndefined: () => Effect.map(chat.post(this.thread, content), ({ id }) => id), onDefined: (part) => Effect.as(chat.edit(this.thread, part.messageId, content), part.messageId) });
            return { messageId, degraded };
        }).pipe(Effect.withSpan('Conversation.requestApproval'));
    }
}

// --- [VALUES] --------------------------------------------------------------------------

const approve = ChatInteraction.button('tool_approve', { label: 'Approve', style: 'primary', value: Approval });
const reject = ChatInteraction.button('tool_reject', { label: 'Reject', style: 'danger', value: Approval });

// --- [OPERATIONS] ----------------------------------------------------------------------

const chooseAttachments = (messages: readonly ChatMessage.ChatMessage[], policy: AttachmentPolicy | undefined, canDownload: boolean) => {
    const { maxSize, maxFiles = Infinity, accept = Function.constTrue } = policy ?? { maxSize: 0 };
    const maxBytes = ByteSize.toNumberUnsafe(ByteSize.fromInputUnsafe(maxSize));
    const choose = (remainingFiles: number, attachment: ChatMessage.Attachment) => {
        const refusals = [
            [!canDownload, 'Unsupported'],
            [!accept(attachment), 'Filtered'],
            [(attachment.size ?? 0) > maxBytes, 'TooLarge'],
            [remainingFiles <= 0, 'OverLimit'],
        ] as const;
        const refusal = refusals.find(([isRefused]) => isRefused);
        return [refusal === undefined ? remainingFiles - 1 : remainingFiles, refusal === undefined ? Result.succeed(attachment) : Result.fail({ attachment, reason: { _tag: refusal[1] } })] as const;
    };
    const [, latestFirst] = Array.mapAccum(messages.toReversed(), maxFiles, (remainingFiles, { author, attachments }) => Array.mapAccum(policy === undefined || author.isSelf ? [] : attachments, remainingFiles, choose));
    return { maxBytes, choices: latestFirst.toReversed() };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Conversation };
