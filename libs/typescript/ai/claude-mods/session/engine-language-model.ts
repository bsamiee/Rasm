import type { ModelCompleteRequest, ModelCompleteResult, ModelForkResult } from 'claude-code';
import { Array, Channel, Effect, Layer, Match, Option, Predicate, Record, Result, Schema, Stream, UndefinedOr } from 'effect';
import { AiError, AnthropicStructuredOutput, LanguageModel, type Prompt, type Response, Tool } from 'effect/ai';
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
type Part = Exclude<Prompt.Message, { readonly role: 'system' }>['content'][number];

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

const decodeAnthropic = Schema.decodeUnknownEffect(Schema.NullishOr(Anthropic));
const decodeJson = Schema.decodeOption(Schema.fromJsonString(Schema.Json));
const decodeReply = Schema.decodeUnknownResult(Reply);
const encodeJson = Schema.encodeUnknownSync(Schema.fromJsonString(Schema.Json));

const failure = (reason: AiError.AiErrorReason) => AiError.make({ module: 'ClaudeCode', method: 'model', reason });
const invalidInput = (description: string) => failure(new AiError.InvalidUserInputError({ description }));
const invalidRequest = (description: string) => failure(new AiError.InvalidRequestError({ description }));

// --- [REQUESTS]

const readOptions = ({ options }: Pick<Prompt.Message, 'options'>) =>
    decodeAnthropic(options['anthropic']).pipe(
        Effect.mapError((error) => invalidInput(error.message)),
        Effect.filterOrFail(
            (value) => value?.citations?.enabled !== true,
            () => invalidRequest('a reply through Claude Code names no citations'),
        ),
        Effect.map((value): typeof Anthropic.Type => value ?? {}),
    );

const readMessage = Effect.fnUntraced(function* (message: Prompt.Message) {
    const { cacheControl } = yield* readOptions(message);
    return message.role === 'system'
        ? ({ role: message.role, system: { text: message.content, ...(Predicate.isNotNullish(cacheControl) && { cache: true as const }) } } as const)
        : ({ role: message.role, cacheControl, parts: yield* Effect.forEach(message.content, (part: Part) => Effect.map(readOptions(part), (options) => ({ part, options }))) } as const);
});

const toFileBlock = (part: Prompt.FilePart, { documentContext, documentTitle }: typeof Anthropic.Type): Effect.Effect<Block, AiError.AiError, HttpClient.HttpClient> => {
    const labels = Record.getSomes({ title: Option.fromNullishOr(documentTitle ?? part.fileName), context: Option.fromNullishOr(documentContext) });
    const content = Effect.mapError(toContentSource(part), ({ message }) => invalidInput(message));
    return Match.value(part.mediaType).pipe(
        Match.when(
            (type: string) => type.startsWith('image/'),
            () => Effect.map(content, (source) => ({ type: 'image', source })),
        ),
        Match.whenOr(
            'application/pdf',
            (type: string) => type.startsWith('text/'),
            () => Effect.map(content, (source) => ({ type: 'document', source, ...labels })),
        ),
        Match.orElse((other) => Effect.fail(invalidInput(`a model reads images, PDF and text, not ${other}`))),
    );
};

const toBlock = Match.fn((part: Part, _options: typeof Anthropic.Type) => part).pipe(
    Match.withReturnType<Effect.Effect<Block | undefined, AiError.AiError, HttpClient.HttpClient>>(),
    Match.discriminators('type')({
        text: ({ text }) => Effect.succeed(text === '' ? undefined : { type: 'text', text }),
        file: (part, _, options) => toFileBlock(part, options),
        reasoning: ({ text }, _, { info }) => Effect.succeed(UndefinedOr.map(info, (detail) => (detail.type === 'thinking' ? { type: detail.type, thinking: text, signature: detail.signature } : { type: detail.type, data: detail.redactedData }))),
        'tool-call': ({ id, name, params }) => Effect.succeed({ type: 'tool_use', id, name, input: params }),
        'tool-result': ({ id, result, isFailure, modelOutput }) => {
            const content: Effect.Effect<string | readonly Block[], AiError.AiError, HttpClient.HttpClient> =
                modelOutput === undefined ? Effect.succeed(Predicate.isString(result) ? result : encodeJson(result)) : Effect.forEach(modelOutput, (part) => (part.type === 'text' ? Effect.succeed({ type: 'text', text: part.text }) : Effect.flatMap(readOptions(part), (options) => toFileBlock(part, options))));
            return Effect.map(content, (text) => ({ type: 'tool_result', tool_use_id: id, content: text, is_error: isFailure }));
        },
    }),
    Match.orElse(() => Effect.undefined),
);

const toMessage = Effect.fnUntraced(function* ({ role, cacheControl, parts }: Exclude<Effect.Success<ReturnType<typeof readMessage>>, { readonly role: 'system' }>) {
    const blocks = yield* Effect.forEach(parts, ({ part, options }) => Effect.map(toBlock(part, options), (block) => (block === undefined || Predicate.isNullish(options.cacheControl) ? block : { ...block, cache_control: options.cacheControl })));
    const content = blocks.filter(Predicate.isNotUndefined);
    return { role: role === 'assistant' ? ('assistant' as const) : ('user' as const), content: Predicate.isNotNullish(cacheControl) && Array.isArrayNonEmpty(content) ? content.with(content.length - 1, { ...Array.lastNonEmpty(content), cache_control: cacheControl }) : content };
});

const toText = Match.type<Part>().pipe(
    Match.withReturnType<Effect.Effect<readonly string[], AiError.AiError>>(),
    Match.when({ type: 'text' }, ({ text }) => Effect.succeed([text])),
    Match.whenOr({ type: 'reasoning' }, { type: 'tool-approval-request' }, { type: 'tool-approval-response' }, () => Effect.succeed([])),
    Match.orElse(({ type }) => Effect.fail(invalidInput(`a fork of the conversation takes text alone, and \`from\` takes a ${type} too`))),
);

const refuse = (isRefused: boolean, description: string) => (isRefused ? Effect.fail(invalidRequest(description)) : Effect.void);

// --- [ANSWERS]

const readJson = (text: string) =>
    Option.isSome(decodeJson(text))
        ? text
        : (FENCES.values()
              .map((fence) => fence.exec(text)?.groups?.['json'])
              .find((candidate) => candidate !== undefined && Option.isSome(decodeJson(candidate))) ?? text);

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
    const blocks = Array.filterMap(content ?? [{ type: 'text', text }], (block) => decodeReply(block));
    const parts = responseFormat.type === 'json' ? [...blocks.filter(({ type }) => type !== 'text'), { type: 'text' as const, text: isSchemaApplied === true ? text : readJson(text) }] : blocks;
    return parts.filter((block) => block.type !== 'text' || block.text !== '').map(toPart);
};

const toEnding = ({ model, usage }: AnsweredResult, parts: ReturnType<typeof toContent>, cap: number | undefined): readonly (Response.ResponseMetadataPartEncoded | Response.FinishPartEncoded)[] => [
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

const toStreamParts = (part: ReturnType<typeof toPart>, index: number): readonly Response.StreamPartEncoded[] => {
    const id = String(index);
    return part.type === 'tool-call' ? [part] : [part.type === 'text' ? { type: 'text-start', id } : { type: 'reasoning-start', id, metadata: part.metadata }, { type: `${part.type}-delta`, id, delta: part.text }, { type: `${part.type}-end`, id }];
};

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

    const readShape = Effect.fnUntraced(function* ({ prompt, responseFormat, toolChoice, tools: offered }: LanguageModel.ProviderOptions) {
        const messages = yield* Effect.forEach(prompt.content, readMessage);
        const tools = toolChoice === 'none' ? [] : offered;
        const asksTools = Array.isReadonlyArrayNonEmpty(tools);
        yield* refuse(asksTools && !isNamed, 'a request that continues a conversation takes no tools');
        const automatic = toolChoice === 'auto' || (Predicate.hasProperty(toolChoice, 'oneOf') && toolChoice.mode !== 'required');
        yield* refuse(asksTools && !automatic, 'Claude Code lets a model choose its tools alone');
        yield* refuse(tools.some(Tool.isProviderDefined), 'Claude Code offers a model no tool its provider runs');
        const schema = responseFormat.type === 'json' ? AnthropicStructuredOutput.toCodecAnthropic(responseFormat.schema).jsonSchema : undefined;
        return { messages, tools, schema, schemaPrompt: Array.fromNullishOr(schema).map((shape) => `Reply with JSON alone, matching this schema:\n${encodeJson(shape)}`) };
    });

    const toRequest = Effect.fnUntraced(function* (request: LanguageModel.ProviderOptions, modelRequest: NonNullable<typeof target>) {
        const { schema, schemaPrompt, tools, messages: prompt } = yield* readShape(request);
        const [conversation, system] = Array.partition(prompt, (message) => (message.role === 'system' ? Result.fail(message.system) : Result.succeed(message)));
        const messages = yield* Effect.forEach(conversation, toMessage);
        return {
            ...modelRequest,
            prompt: [...messages, ...schemaPrompt.map((text) => ({ role: 'user' as const, content: [{ type: 'text', text }] }))],
            ...(Array.isReadonlyArrayNonEmpty(system) && { system }),
            ...(isNamed && schema !== undefined && { schema }),
            ...(Array.isReadonlyArrayNonEmpty(tools) && { tools: tools.map((tool) => ({ name: String(tool.name), description: Tool.getDescription(tool) ?? String(tool.name), inputSchema: Tool.getJsonSchema(tool) })) }),
        };
    }, provide);

    const fork = Effect.fnUntraced(function* (request: LanguageModel.ProviderOptions) {
        const { messages, schemaPrompt } = yield* readShape(request);
        const texts = yield* Effect.forEach(messages, (message) =>
            message.role === 'system'
                ? Effect.succeed([message.system.text])
                : Effect.map(
                      Effect.forEach(message.parts, ({ part }) => toText(part)),
                      Array.flatten,
                  ),
        );
        return yield* Effect.mapError(engine.model.fork({ prompt: [...texts.flat(), ...schemaPrompt].join('\n\n'), ...(effort !== undefined && { effort }) }), mapRefusal);
    });

    const toAnswer = Effect.fnUntraced(function* (request: LanguageModel.ProviderOptions, reply: ModelForkResult) {
        const result = yield* toAnsweredResult(reply);
        const content = toContent(request, result);
        return { content, ending: toEnding(result, content, target?.maxTokens) };
    });

    const generate = Effect.fnUntraced(function* (request: LanguageModel.ProviderOptions) {
        const reply = yield* target === undefined ? fork(request) : Effect.mapError(engine.model.complete(yield* toRequest(request, target)), mapRefusal);
        return yield* toAnswer(request, reply);
    });

    const stream = Effect.fnUntraced(function* (request: LanguageModel.ProviderOptions) {
        const finish = (reply: ModelForkResult) => Effect.map(toAnswer(request, reply), ({ content, ending }): Array.NonEmptyArray<Response.StreamPartEncoded> => [{ type: 'text-end', ...TEXT_PART }, ...content.filter((part) => part.type === 'tool-call'), ...ending]);
        return target === undefined || thinking
            ? yield* Effect.map(generate(request), ({ content, ending }) => Stream.fromIterable<Response.StreamPartEncoded>([...content.flatMap(toStreamParts), ...ending]))
            : engine.model.stream(yield* toRequest(request, target)).pipe(
                  Channel.mapError(mapRefusal),
                  Channel.map(({ text }) => Array.of<Response.StreamPartEncoded>({ type: 'text-delta', ...TEXT_PART, delta: text })),
                  Channel.concatWith((reply) => Channel.fromEffect(finish(reply))),
                  Stream.fromChannel,
                  Stream.prepend<Response.StreamPartEncoded>([{ type: 'text-start', ...TEXT_PART }]),
              );
    });

    return yield* LanguageModel.make({ codecTransformer: AnthropicStructuredOutput.toCodecAnthropic, generateText: (request) => Effect.map(generate(request), ({ content, ending }): Response.PartEncoded[] => [...content, ...ending]), streamText: (request) => Stream.unwrap(stream(request)) });
});

const EngineLanguageModel = { make, layer: (options?: Parameters<typeof make>[0]) => Layer.effect(LanguageModel.LanguageModel, make(options)) };

// --- [EXPORTS] -------------------------------------------------------------------------

export { EngineLanguageModel };
