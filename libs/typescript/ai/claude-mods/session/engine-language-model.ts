import type { ModelCompleteRequest, ModelCompleteResult, ModelForkResult } from 'claude-code';
import { Array, Channel, Effect, Layer, Match, Option, Predicate, Record, Result, Schema, Stream } from 'effect';
import { AiError, AnthropicStructuredOutput, LanguageModel, Prompt, type Response, Tool } from 'effect/ai';
import type { HttpClient } from 'effect/http';
import type { ModError } from '#/errors';
import { toContentSource } from '#/host/to-content-source';
import { Engine } from '#/session/engine';

// --- [VALUES] --------------------------------------------------------------------------

const FENCES = [/```(?:json)?[\t\r ]*\n(?<json>[\s\S]*)```/v, /```(?:json)?[\t\r ]*\n(?<json>[\s\S]*?)```/v] as const;
const TEXT_PART = { id: 'text' } as const;

// --- [TYPES] ---------------------------------------------------------------------------

type AnsweredResult = Extract<ModelCompleteResult, { readonly isAnswered: true }>;
type Block = NonNullable<AnsweredResult['content']>[number];
type Message = Exclude<Prompt.Message, { readonly role: 'system' }>;
type Part = Message['content'][number];

const Anthropic = Schema.Struct({
    cacheControl: Schema.optional(Schema.Json),
    citations: Schema.optional(Schema.NullOr(Schema.Struct({ enabled: Schema.optional(Schema.NullOr(Schema.Boolean)) }))),
    documentContext: Schema.optional(Schema.NullOr(Schema.String)),
    documentTitle: Schema.optional(Schema.NullOr(Schema.String)),
    info: Schema.optional(Schema.Union([Schema.Struct({ type: Schema.Literal('thinking'), signature: Schema.String }), Schema.Struct({ type: Schema.Literal('redacted_thinking'), redactedData: Schema.String })])),
});
const Reply = Schema.Union([
    Schema.Struct({ type: Schema.Literal('text'), text: Schema.String }),
    Schema.Struct({ type: Schema.Literal('thinking'), thinking: Schema.String, signature: Schema.String }),
    Schema.Struct({ type: Schema.Literal('redacted_thinking'), data: Schema.String }),
    Schema.Struct({ type: Schema.Literal('tool_use'), id: Schema.String, name: Schema.String, input: Schema.Json }),
]);

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeAnthropic = Schema.decodeUnknownOption(Anthropic);
const checkAnthropic = Schema.decodeUnknownEffect(Schema.NullishOr(Anthropic));
const decodeJson = Schema.decodeOption(Schema.fromJsonString(Schema.Json));
const decodeReply = Schema.decodeUnknownOption(Reply);
const encodeJson = Schema.encodeUnknownSync(Schema.fromJsonString(Schema.Json));

const failure = (reason: AiError.AiErrorReason) => AiError.make({ module: 'ClaudeCode', method: 'model', reason });
const invalidInput = (description: string) => failure(new AiError.InvalidUserInputError({ description }));
const invalidRequest = (description: string) => failure(new AiError.InvalidRequestError({ description }));

// --- [REQUESTS]

const partsOf = (message: Prompt.Message): readonly Part[] => (message.role === 'system' ? [Prompt.textPart({ text: message.content })] : Array.fromIterable<Part>(message.content));

const optionsOf = ({ options }: Pick<Prompt.Message, 'options'>): Partial<typeof Anthropic.Type> => Option.getOrElse(decodeAnthropic(options['anthropic']), () => ({}));

const markLast = (owner: Pick<Prompt.Message, 'options'>, blocks: readonly Block[]): readonly Block[] => {
    const { cacheControl } = optionsOf(owner);
    return Predicate.isNullish(cacheControl) ? blocks : blocks.map((block, index) => (index === blocks.length - 1 ? { ...block, cache_control: cacheControl } : block));
};

const toFileBlock = (part: Prompt.FilePart): Effect.Effect<Block, AiError.AiError, HttpClient.HttpClient> => {
    const { documentContext, documentTitle } = optionsOf(part);
    const labels = Record.getSomes({ title: Option.fromNullishOr(documentTitle ?? part.fileName), context: Option.fromNullishOr(documentContext) });
    const content = Effect.mapError(toContentSource(part), ({ message }) => invalidInput(message));
    return Match.value(part.mediaType).pipe(
        Match.when(
            (type: string) => type.startsWith('image/'),
            () => Effect.map(content, (source) => ({ type: 'image', source })),
        ),
        Match.when(
            (type: string) => type === 'application/pdf' || type.startsWith('text/'),
            () => Effect.map(content, (source) => ({ type: 'document', source, ...labels })),
        ),
        Match.orElse((other) => Effect.fail(invalidInput(`a model reads images, PDF and text, not ${other}`))),
    );
};

const toBlocks = Match.type<Part>().pipe(
    Match.withReturnType<Effect.Effect<readonly Block[], AiError.AiError, HttpClient.HttpClient>>(),
    Match.discriminators('type')({
        text: ({ text }) => Effect.succeed(text === '' ? [] : [{ type: 'text', text }]),
        file: (part) => Effect.map(toFileBlock(part), Array.of),
        reasoning: (part) => Effect.succeed(Array.fromNullishOr(optionsOf(part).info).map((info) => (info.type === 'thinking' ? { type: info.type, thinking: part.text, signature: info.signature } : { type: info.type, data: info.redactedData }))),
        'tool-call': ({ id, name, params }) => Effect.succeed([{ type: 'tool_use', id, name, input: params }]),
        'tool-result': ({ id, result, isFailure, modelOutput }) => {
            const content: Effect.Effect<string | readonly Block[], AiError.AiError, HttpClient.HttpClient> =
                modelOutput === undefined ? Effect.succeed(Predicate.isString(result) ? result : encodeJson(result)) : Effect.forEach(modelOutput, (part) => (part.type === 'text' ? Effect.succeed({ type: 'text', text: part.text }) : toFileBlock(part)));
            return Effect.map(content, (text) => [{ type: 'tool_result', tool_use_id: id, content: text, is_error: isFailure }]);
        },
    }),
    Match.orElse(() => Effect.succeed([])),
);

const toMessage = Effect.fnUntraced(function* (message: Message) {
    const blocks = yield* Effect.forEach(partsOf(message), (part) => Effect.map(toBlocks(part), (partBlocks) => markLast(part, partBlocks)));
    return { role: message.role === 'assistant' ? ('assistant' as const) : ('user' as const), content: [...markLast(message, blocks.flat())] };
});

const toText = Match.type<Part>().pipe(
    Match.withReturnType<Effect.Effect<readonly string[], AiError.AiError>>(),
    Match.when({ type: 'text' }, ({ text }) => Effect.succeed([text])),
    Match.whenOr({ type: 'reasoning' }, { type: 'tool-approval-request' }, { type: 'tool-approval-response' }, () => Effect.succeed([])),
    Match.orElse(({ type }) => Effect.fail(invalidInput(`a fork of the conversation takes text alone, and \`from\` takes a ${type} too`))),
);

const refuse = (isRefused: boolean, description: string) => (isRefused ? Effect.fail(invalidRequest(description)) : Effect.void);
const checkOptions = (message: Prompt.Message) =>
    Effect.forEach(
        [message, ...partsOf(message)],
        ({ options }) =>
            checkAnthropic(options['anthropic']).pipe(
                Effect.mapError((error) => invalidInput(error.message)),
                Effect.flatMap((anthropic) => refuse(anthropic?.citations?.enabled === true, 'a reply through Claude Code names no citations')),
            ),
        { discard: true },
    );
const isServed = ({ toolChoice }: LanguageModel.ProviderOptions) => toolChoice === 'auto' || (Predicate.hasProperty(toolChoice, 'oneOf') && toolChoice.mode !== 'required');
const offeredTools = ({ toolChoice, tools }: LanguageModel.ProviderOptions) => (toolChoice === 'none' ? [] : tools);

// --- [ANSWERS]

const readJson = (text: string) => Array.findFirst([text, ...FENCES.map((fence) => fence.exec(text)?.groups?.['json'] ?? '')], (candidate) => Option.isSome(decodeJson(candidate))).pipe(Option.getOrElse(() => text));

const toPart = Match.type<typeof Reply.Type>().pipe(
    Match.withReturnType<Response.TextPartEncoded | Response.ReasoningPartEncoded | Response.ToolCallPartEncoded>(),
    Match.discriminatorsExhaustive('type')({
        text: ({ text }) => ({ type: 'text', text }),
        thinking: ({ thinking, ...info }) => ({ type: 'reasoning', text: thinking, metadata: { anthropic: { info } } }),
        redacted_thinking: ({ type, data }) => ({ type: 'reasoning', text: '', metadata: { anthropic: { info: { type, redactedData: data } } } }),
        tool_use: ({ id, name, input }) => ({ type: 'tool-call', id, name, params: input }),
    }),
);

const toContent = ({ responseFormat }: LanguageModel.ProviderOptions, { content, text, isSchemaApplied }: AnsweredResult) => {
    const blocks = Array.getSomes((content ?? [{ type: 'text', text }]).map((block) => decodeReply(block)));
    const answer = { type: 'text' as const, text: isSchemaApplied === true ? text : readJson(text) };
    return (responseFormat.type === 'json' ? [...blocks.filter(({ type }) => type !== 'text'), answer] : blocks).filter((block) => block.type !== 'text' || block.text !== '').map(toPart);
};

const toEnding = ({ model, usage }: AnsweredResult, parts: readonly { readonly type: string }[], cap: number | undefined): readonly (Response.ResponseMetadataPartEncoded | Response.FinishPartEncoded)[] => [
    ...Array.fromNullishOr(model).map((modelId) => ({ type: 'response-metadata' as const, modelId })),
    {
        type: 'finish',
        reason: Match.value({ isCut: cap !== undefined && usage.output_tokens >= cap, isCalling: parts.some(({ type }) => type === 'tool-call') }).pipe(
            Match.withReturnType<'length' | 'tool-calls' | 'stop'>(),
            Match.when({ isCut: true }, () => 'length'),
            Match.when({ isCalling: true }, () => 'tool-calls'),
            Match.orElse(() => 'stop'),
        ),
        usage: {
            inputTokens: { uncached: usage.input_tokens, cacheRead: usage.cache_read_input_tokens, cacheWrite: usage.cache_creation_input_tokens, total: usage.input_tokens + usage.cache_read_input_tokens + usage.cache_creation_input_tokens },
            outputTokens: { total: usage.output_tokens, text: undefined, reasoning: undefined },
        },
    },
];

const toStreamParts = (part: ReturnType<typeof toPart>, index: number): readonly Response.StreamPartEncoded[] =>
    Match.value(part).pipe(
        Match.withReturnType<readonly Response.StreamPartEncoded[]>(),
        Match.discriminatorsExhaustive('type')({
            text: ({ text }) => [
                { type: 'text-start', id: `${index}` },
                { type: 'text-delta', id: `${index}`, delta: text },
                { type: 'text-end', id: `${index}` },
            ],
            reasoning: ({ text, metadata }) => [
                { type: 'reasoning-start', id: `${index}`, metadata },
                { type: 'reasoning-delta', id: `${index}`, delta: text },
                { type: 'reasoning-end', id: `${index}` },
            ],
            'tool-call': (call) => [call],
        }),
    );

const toAnsweredResult = Match.type<ModelForkResult>().pipe(
    Match.withReturnType<Effect.Effect<AnsweredResult, AiError.AiError>>(),
    Match.when({ isAnswered: true }, (answered) => Effect.succeed(answered)),
    Match.when({ reason: 'empty-reply' }, ({ model, usage }) => Effect.succeed({ isAnswered: true, text: '', usage, ...(model !== undefined && { model }) })),
    Match.when({ reason: 'aborted' }, () => Effect.interrupt),
    Match.when({ reason: 'nothing-to-fork' }, () => Effect.fail(invalidInput('the conversation has no request to continue yet'))),
    Match.when({ reason: 'api-error' }, ({ status, error }) => Effect.fail(failure(status === null ? new AiError.InternalProviderError({ description: error }) : AiError.reasonFromHttpStatus({ status, description: error })))),
    Match.exhaustive,
);

// --- [COMPOSITION] ---------------------------------------------------------------------

const make = Effect.fnUntraced(function* (options: Partial<Omit<ModelCompleteRequest, 'prompt' | 'schema' | 'system' | 'timeoutMs' | 'tools'>> = {}) {
    const { effort, from, model, thinking = false, maxTokens = thinking ? 16_384 : 1024 } = options;
    const engine = yield* Engine;
    const provide = Effect.provideContext(yield* Effect.context<HttpClient.HttpClient>());
    const modelOptions = model === undefined ? undefined : { ...options, model, maxTokens };
    const target = from === undefined ? modelOptions : { ...options, from };
    const isNamed = from === undefined && model !== undefined;
    const mapRefusal = ({ message }: ModError) => (isNamed ? invalidRequest(message) : invalidInput(message));
    const readShape = Effect.fnUntraced(function* (request: LanguageModel.ProviderOptions) {
        yield* Effect.forEach(request.prompt.content, checkOptions, { discard: true });
        const tools = offeredTools(request);
        const asksTools = Array.isReadonlyArrayNonEmpty(tools);
        yield* refuse(asksTools && !isNamed, 'a request that continues a conversation takes no tools');
        yield* refuse(asksTools && !isServed(request), 'Claude Code lets a model choose its tools alone');
        yield* refuse(tools.some(Tool.isProviderDefined), 'Claude Code offers a model no tool its provider runs');
        const { responseFormat } = request;
        const schema = responseFormat.type === 'json' ? AnthropicStructuredOutput.toCodecAnthropic(responseFormat.schema).jsonSchema : undefined;
        return { tools, schema, schemaPrompt: Array.fromNullishOr(schema).map((shape) => `Reply with JSON alone, matching this schema:\n${encodeJson(shape)}`) };
    });
    const toRequest = Effect.fnUntraced(function* (request: LanguageModel.ProviderOptions, modelRequest: NonNullable<typeof target>) {
        const { schema, schemaPrompt, tools } = yield* readShape(request);
        const [conversation, instructions] = Array.partition(request.prompt.content, (message) => (message.role === 'system' ? Result.fail(message) : Result.succeed(message)));
        const system = instructions.map((message) => ({ text: message.content, ...(Predicate.isNotNullish(optionsOf(message).cacheControl) && { cache: true as const }) }));
        const messages = yield* Effect.forEach(conversation, (message) => toMessage(message));
        return {
            ...modelRequest,
            prompt: [...messages, ...schemaPrompt.map((text) => ({ role: 'user' as const, content: [{ type: 'text', text }] }))],
            ...(Array.isReadonlyArrayNonEmpty(system) && { system }),
            ...(isNamed && schema !== undefined && { schema }),
            ...(Array.isReadonlyArrayNonEmpty(tools) && { tools: tools.map((tool) => ({ name: String(tool.name), description: Tool.getDescription(tool) ?? String(tool.name), inputSchema: Tool.getJsonSchema(tool) })) }),
        };
    }, provide);
    const fork = Effect.fnUntraced(function* (request: LanguageModel.ProviderOptions) {
        const { schemaPrompt } = yield* readShape(request);
        const texts = yield* Effect.forEach(request.prompt.content, (message) => Effect.map(Effect.forEach(partsOf(message), toText), Array.flatten));
        return yield* Effect.mapError(engine.model.fork({ prompt: [...texts.flat(), ...schemaPrompt].join('\n\n'), ...(effort !== undefined && { effort }) }), mapRefusal);
    });
    const complete = (request: LanguageModel.ProviderOptions, modelRequest: NonNullable<typeof target>) => Effect.flatMap(toRequest(request, modelRequest), (payload) => Effect.mapError(engine.model.complete(payload), mapRefusal));
    const toAnswer = (request: LanguageModel.ProviderOptions, result: AnsweredResult) => {
        const content = toContent(request, result);
        return { content, ending: toEnding(result, content, target?.maxTokens) };
    };
    const generate = (request: LanguageModel.ProviderOptions) =>
        Effect.map(
            Effect.flatMap(target === undefined ? fork(request) : complete(request, target), (reply: ModelForkResult) => toAnsweredResult(reply)),
            (result) => toAnswer(request, result),
        );
    const streamLive = (request: LanguageModel.ProviderOptions, modelRequest: NonNullable<typeof target>) =>
        Stream.unwrap(
            Effect.map(toRequest(request, modelRequest), (payload) =>
                engine.model.stream(payload).pipe(
                    Channel.mapError(mapRefusal),
                    Channel.map(({ text }) => Array.of<Response.StreamPartEncoded>({ type: 'text-delta', ...TEXT_PART, delta: text })),
                    Channel.concatWith((result) =>
                        Channel.fromEffect(
                            Effect.map(toAnsweredResult(result), (answer) => {
                                const { content, ending } = toAnswer(request, answer);
                                return Array.prepend<Response.StreamPartEncoded, Response.StreamPartEncoded>([...content.filter((part) => part.type === 'tool-call'), ...ending], { type: 'text-end', ...TEXT_PART });
                            }),
                        ),
                    ),
                    Stream.fromChannel,
                    Stream.prepend<Response.StreamPartEncoded>([{ type: 'text-start', ...TEXT_PART }]),
                ),
            ),
        );
    const streamWhole = (request: LanguageModel.ProviderOptions) => Stream.unwrap(Effect.map(generate(request), ({ content, ending }) => Stream.fromIterable<Response.StreamPartEncoded>([...content.flatMap(toStreamParts), ...ending])));
    return yield* LanguageModel.make({
        codecTransformer: AnthropicStructuredOutput.toCodecAnthropic,
        generateText: (request) => Effect.map(generate(request), ({ content, ending }): Response.PartEncoded[] => [...content, ...ending]),
        streamText: (request) => (target === undefined || thinking ? streamWhole(request) : streamLive(request, target)),
    });
});

const EngineLanguageModel = { make, layer: (options?: Parameters<typeof make>[0]) => Layer.effect(LanguageModel.LanguageModel, make(options)) };

// --- [EXPORTS] -------------------------------------------------------------------------

export { EngineLanguageModel };
