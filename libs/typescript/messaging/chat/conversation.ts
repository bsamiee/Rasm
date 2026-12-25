import { Array, ByteSize, Chunk, Data, Effect, Function, Match, Number, Option, Predicate, Ref, Result, Schema, Stream, String, Struct, UndefinedOr } from 'effect';
import { Prompt, type Response, type Tool } from 'effect/ai';
import { Chat, ChatInteraction, ChatMarkdown, type ChatMessage, type ChatThread } from 'effect/chat';
import { degradeContent } from '#/degrade-content';

// --- [TYPES] ---------------------------------------------------------------------------

const Approval = Schema.Struct({ approvalId: Schema.NonEmptyString });
const Decision = Schema.Struct({ ...Approval.fields, ...Struct.pick(Prompt.ToolApprovalResponsePart.fields, ['approved', 'reason']), ...Struct.pick(ChatInteraction.ModalSubmitted.fields, ['userId', 'thread', 'messageId']) });

class Conversation extends Data.Class<{ readonly thread: ChatThread.ChatThread }> {
    static readonly Decision = Decision;

    static readonly layerApprovals = <R = never>(onDecision: (decision: typeof Decision.Type, message: Prompt.ToolMessage) => Effect.Effect<unknown, never, R>, { rejection }: { readonly rejection?: { readonly title: string; readonly label: string; readonly placeholder?: string | undefined } | undefined } = {}) => {
        const decide = (approved: boolean, { approvalId }: typeof Approval.Type, from: Pick<typeof Decision.Type, 'userId' | 'thread'> & { readonly messageId: string | undefined }, reason?: string) => {
            const response = { approvalId, approved, ...(reason !== undefined && { reason }) };
            return onDecision({ ...response, ...Struct.pick(from, ['userId', 'thread']), ...(from.messageId !== undefined && { messageId: from.messageId }) }, Prompt.toolMessage({ content: [Prompt.toolApprovalResponsePart(response)] }));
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
        readonly attachments?: { readonly maxSize: ByteSize.Input; readonly maxFiles?: number | undefined; readonly accept?: ((attachment: ChatMessage.Attachment) => boolean) | undefined } | undefined;
        readonly formatUserMessage?: ((message: ChatMessage.ChatMessage) => string) | undefined;
    } = {}) {
        return Effect.gen({ self: this }, function* () {
            const { thread } = this;
            const chat = yield* Chat.Chat;
            const { capabilities } = yield* chat.descriptor(thread.platform);
            const collected = yield* capabilities.has('history') ? Effect.map(chat.history(thread, { direction: 'backward', from }).pipe(Stream.take(maxMessages), Stream.runCollect), Array.reverse) : Effect.succeed(fallbackMessages);
            const opener = yield* includeOpener && capabilities.has('opener') ? chat.opener(thread) : Effect.succeedNone;
            const messages = [...Array.fromOption(opener).filter((root) => !collected.some(({ id }) => id === root.id)), ...collected];
            const budget = yield* Ref.make(attachments?.maxFiles ?? Infinity);
            const readFiles = UndefinedOr.match(attachments, {
                onUndefined: () => () => Effect.succeed<[never[], never[]]>([[], []]),
                onDefined: ({ maxSize, accept = Function.constTrue }) => {
                    const maxBytes = ByteSize.toNumberUnsafe(ByteSize.fromInputUnsafe(maxSize));
                    return Effect.partition((attachment: ChatMessage.Attachment) =>
                        Match.value(attachment).pipe(
                            Match.when(
                                () => !capabilities.has('download'),
                                () => Effect.fail({ _tag: 'Unsupported' as const }),
                            ),
                            Match.when(Predicate.not(accept), () => Effect.fail({ _tag: 'Filtered' as const })),
                            Match.when(
                                ({ size = 0 }) => size > maxBytes,
                                () => Effect.fail({ _tag: 'TooLarge' as const }),
                            ),
                            Match.orElse(() =>
                                Effect.filterOrFail(
                                    Ref.getAndUpdate(budget, Number.decrement),
                                    (left) => left > 0,
                                    () => ({ _tag: 'OverLimit' as const }),
                                ),
                            ),
                            Effect.andThen(() => Stream.mkUint8Array(chat.download(thread, attachment, { maxBytes })).pipe(Effect.mapError((error) => ({ _tag: 'Failed' as const, error })))),
                            Effect.mapBoth({ onSuccess: (data) => Prompt.filePart({ mediaType: attachment.contentType ?? 'application/octet-stream', fileName: attachment.name, data }), onFailure: (reason) => ({ attachment, reason }) }),
                        ),
                    );
                },
            });
            const [turns, skipped] = Array.unzip(
                yield* Effect.forEach(
                    messages,
                    Match.type<ChatMessage.ChatMessage>().pipe(
                        Match.when({ author: { isSelf: true } }, ({ text }) => Effect.succeed([Prompt.assistantMessage({ content: [Prompt.textPart({ text })] }), []] as const)),
                        Match.orElse((message) => Effect.map(readFiles(message.attachments), ([files, refused]) => [Prompt.userMessage({ content: [...[Prompt.textPart({ text: formatUserMessage(message) })].filter(({ text }) => String.isNonEmpty(text) || files.length === 0), ...files] }), refused] as const)),
                    ),
                ),
            );
            return { prompt: Prompt.fromMessages([...Array.fromNullishOr(system).map((content) => Prompt.systemMessage({ content })), ...turns]), messages, skippedAttachments: skipped.flat() };
        }).pipe(Effect.withSpan('Conversation.readPrompt'));
    }

    reply<Tools extends Record<string, Tool.Any>, Mode extends Response.ToolParametersMode = 'decoded', E = never, R = never, RPart = never>(
        parts: Stream.Stream<Response.StreamPart<Tools, Mode>, E, R>,
        { stopSignal = Effect.never, ...options }: ChatMarkdown.Options<RPart> & { readonly recipient?: string | undefined; readonly stopSignal?: Effect.Effect<void> | undefined } = {},
    ) {
        return Effect.gen({ self: this }, function* () {
            const recorded = yield* Ref.make(Chunk.empty<Response.StreamPart<Tools, Mode>>());
            const deltas = Stream.filterMapEffect(parts, (part) => {
                const capture = part.type === 'tool-approval-request' || part.type === 'tool-call' || part.type === 'finish' ? Ref.update(recorded, Chunk.append(part)) : Effect.void;
                return Effect.as(capture, part.type === 'text-delta' ? Result.succeed(part.delta) : Result.failVoid);
            });
            const markdown = yield* ChatMarkdown.stream(this.thread, Stream.interruptWhen(deltas, stopSignal), options);
            const seen = Chunk.toReadonlyArray(yield* Ref.get(recorded));
            const toolCalls = seen.filter((part) => part.type === 'tool-call');
            return {
                markdown,
                toolCalls,
                approvalRequests: seen.filter((part) => part.type === 'tool-approval-request').map(({ approvalId, toolCallId }) => ({ approvalId, toolCallId, toolName: toolCalls.find(({ id }) => id === toolCallId)?.name })),
                finishReason: Array.findLast(seen, (part) => part.type === 'finish').pipe(Option.map(({ reason }) => reason)),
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

// --- [COMPOSITION] ---------------------------------------------------------------------

const approve = ChatInteraction.button('tool_approve', { label: 'Approve', style: 'primary', value: Approval });
const reject = ChatInteraction.button('tool_reject', { label: 'Reject', style: 'danger', value: Approval });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Conversation };
