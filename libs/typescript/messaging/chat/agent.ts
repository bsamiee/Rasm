import { Array, Chunk, Effect, Function, Match, Number, Option, Predicate, Record, Ref, Result, Schema, Stream, String, Struct, UndefinedOr } from 'effect';
import { Prompt, type Response, type Tool } from 'effect/ai';
import { Chat, type ChatAdapter, ChatInteraction, ChatMarkdown, type ChatMessage, type ChatThread } from 'effect/chat';

// --- [MODELS] --------------------------------------------------------------------------

class Decision extends Schema.Opaque<Decision>()(
    Schema.Struct({
        approvalId: Schema.NonEmptyString,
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

// --- [COMPOSITION] ---------------------------------------------------------------------

const approve = ChatInteraction.button('tool_approve', { label: 'Approve', style: 'primary', value: Decision.mapFields(Struct.pick(['approvalId'])) });
const reject = ChatInteraction.button('tool_reject', { label: 'Reject', style: 'danger', value: approve.value });
const actions = (approvalId: string, labels?: { readonly approve?: string | undefined; readonly reject?: string | undefined }) => [approve.of({ approvalId }, { label: labels?.approve }), reject.of({ approvalId }, { label: labels?.reject })] as const;

const Agent = {
    Approval: {
        Payload: approve.value,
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
            const edit = descriptor.capabilities.has('edit') ? request.edit : undefined;
            const { degraded, ...rendered } = degradeContent(descriptor, { markdown: [...Array.fromNullishOr(edit?.markdownPrefix), `${subject} requires approval.`, ...Array.fromNullishOr(request.summary)].join('\n\n'), actions: actions(request.approvalId, request.labels) });
            const messageId = yield* UndefinedOr.match(edit, {
                onUndefined: () => Effect.map(chat.post(thread, rendered), ({ id }) => id),
                onDefined: ({ messageId: id }) => Effect.as(chat.edit(thread, id, rendered), id),
            });
            return { messageId, degraded };
        }),
        group: <R = never>(onDecision: (decision: Decision) => Effect.Effect<ChatInteraction.ClickReply, never, R>) => {
            const group = ChatInteraction.group(approve, reject);
            return { group, layer: group.toLayer(Record.map({ [approve.id]: true, [reject.id]: false }, (approved) => (click: ChatInteraction.Click<Pick<Decision, 'approvalId'>>) => onDecision({ ...click.value, approved, ...Struct.pick(click, ['userId', 'thread', 'messageId']) }))) };
        },
    },
    degradeContent,
    hydratePrompt: Effect.fn('Agent.hydratePrompt')(function* (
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
        const source = capabilities.has('history') ? ('history' as const) : ('fallback' as const);
        const collected = yield* source === 'history' ? Effect.map(chat.history(thread, { direction: 'backward', from }).pipe(Stream.take(maxMessages), Stream.runCollect), Array.reverse) : Effect.succeed(fallbackMessages);
        const opener = yield* includeOpener && capabilities.has('opener') ? chat.opener(thread) : Effect.succeedNone;
        const messages = [...Array.fromOption(opener).filter((root) => !collected.some(({ id }) => id === root.id)), ...collected];
        const budget = yield* Ref.make(attachments?.maxFiles ?? Infinity);
        const hydrateFiles = UndefinedOr.match(attachments, {
            onUndefined: () => () => Effect.succeed<[never[], never[]]>([[], []]),
            onDefined: ({ maxBytes, accept = Function.constTrue }) =>
                Effect.partition((attachment: ChatMessage.Attachment) =>
                    Match.value(attachment).pipe(
                        Match.when(
                            () => !capabilities.has('download'),
                            () => Effect.fail({ _tag: 'Unsupported' as const }),
                        ),
                        Match.when(Predicate.not(accept), () => Effect.fail({ _tag: 'Filtered' as const })),
                        Match.when({ size: Number.isGreaterThan(maxBytes) }, () => Effect.fail({ _tag: 'TooLarge' as const })),
                        Match.orElse(() => Ref.getAndUpdate(budget, Number.decrement).pipe(Effect.filterOrFail(Number.isGreaterThan(0), () => ({ _tag: 'OverLimit' as const })))),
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
    }),
    streamReply: Effect.fnUntraced(function* <Tools extends Record<string, Tool.Any>, Mode extends Response.ToolParametersMode = 'decoded', E = never, R = never, RPart = never>(
        thread: ChatThread.ChatThread,
        parts: Stream.Stream<Response.StreamPart<Tools, Mode>, E, R>,
        { stopSignal, ...options }: ChatMarkdown.Options<RPart> & { readonly recipient?: string | undefined; readonly stopSignal?: Effect.Effect<void> | undefined } = {},
    ) {
        const recorded = yield* Ref.make(Chunk.empty<Response.StreamPart<Tools, Mode>>());
        const deltas = Stream.filterMapEffect(parts, (part) => (part.type === 'text-delta' ? Effect.succeed(Result.succeed(part.delta)) : Ref.update(recorded, Chunk.append(part)).pipe(Effect.as(Result.failVoid))));
        const markdown = yield* ChatMarkdown.stream(thread, UndefinedOr.match(stopSignal, { onUndefined: () => deltas, onDefined: (signal) => Stream.interruptWhen(deltas, signal) }), options);
        const seen = Chunk.toReadonlyArray(yield* Ref.get(recorded));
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
