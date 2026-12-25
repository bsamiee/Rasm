import type { ModelCompleteRequest, ModelCompleteResult, ModelForkResult } from 'claude-code';
import { Array, Channel, Effect, Layer, Match, Option, Predicate, Schema, Stream } from 'effect';
import { AiError, AnthropicStructuredOutput, LanguageModel, type Prompt, type Response, Tool } from 'effect/ai';
import type { ModError } from '#/errors';
import { toSource } from '#/host/to-source';
import { Engine } from '#/session/engine';

// --- [VALUES] --------------------------------------------------------------------------

const FENCES = [/```(?:json)?[\t\r ]*\n(?<json>[\s\S]*)```/v, /```(?:json)?[\t\r ]*\n(?<json>[\s\S]*?)```/v] as const;
const TEXT_PART = { id: 'text' } as const;

// --- [TYPES] ---------------------------------------------------------------------------

type Answered = Extract<ModelCompleteResult, { readonly isAnswered: true }>;
type Block = NonNullable<Answered['content']>[number];

const ToolUse = Schema.Struct({ type: Schema.Literal('tool_use'), id: Schema.String, name: Schema.String, input: Schema.Json });

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeJson = Schema.decodeOption(Schema.fromJsonString(Schema.Json));
const encodeJson = Schema.encodeUnknownSync(Schema.fromJsonString(Schema.Json));
const decodeToolUse = Schema.decodeUnknownOption(ToolUse);

const invalidRequest = (description: string) => AiError.make({ module: 'ClaudeCode', method: 'model', reason: new AiError.InvalidRequestError({ description }) });

const toBlocks = Match.type<Exclude<Prompt.Message, { readonly role: 'system' }>['content'][number]>().pipe(
    Match.withReturnType<readonly Block[]>(),
    Match.discriminators('type')({
        text: ({ text }) => [{ type: 'text', text }],
        file: (part) => [{ type: part.mediaType.startsWith('image/') ? 'image' : 'document', source: toSource(part) }],
        'tool-call': ({ id, name, params }) => [{ type: 'tool_use', id, name, input: params }],
        'tool-result': ({ id, result, isFailure }) => [{ type: 'tool_result', tool_use_id: id, content: encodeJson(result), is_error: isFailure }],
    }),
    Match.orElse(Array.empty<Block>),
);

const toRequest = ({ prompt, responseFormat, tools }: LanguageModel.ProviderOptions) => {
    const schema = responseFormat.type === 'json' ? AnthropicStructuredOutput.toCodecAnthropic(responseFormat.schema).jsonSchema : undefined;
    const system = prompt.content.flatMap((message) => (message.role === 'system' ? [message.content] : []));
    const messages = prompt.content.flatMap((message) => (message.role === 'system' ? [] : [{ role: message.role === 'assistant' ? ('assistant' as const) : ('user' as const), content: Array.fromIterable<Parameters<typeof toBlocks>[0]>(message.content).flatMap(toBlocks) }]));
    const shape = schema === undefined ? [] : [{ role: 'user' as const, content: [{ type: 'text', text: `Reply with JSON alone, matching this schema:\n${encodeJson(schema)}` }] }];
    return {
        prompt: [...messages, ...shape],
        ...(Array.isReadonlyArrayNonEmpty(system) && { system: system.join('\n\n') }),
        ...(schema !== undefined && { schema }),
        ...(Array.isReadonlyArrayNonEmpty(tools) && { tools: tools.map((tool) => ({ name: String(tool.name), description: Tool.getDescription(tool) ?? String(tool.name), inputSchema: Tool.getJsonSchema(tool) })) }),
    };
};

const toText = ({ system, prompt }: ReturnType<typeof toRequest>) => [...Array.fromNullishOr(system), ...prompt.flatMap(({ content }) => content.flatMap(({ text }) => (Predicate.isString(text) ? [text] : [])))].join('\n\n');

const readJson = (text: string) => Array.findFirst([text, ...FENCES.map((fence) => fence.exec(text)?.groups?.['json'] ?? '')], (candidate) => Option.isSome(decodeJson(candidate))).pipe(Option.getOrElse(() => text));

const toFinish = ({ content = [], usage }: Pick<Answered, 'content' | 'usage'>): readonly (Response.FinishPartEncoded | Response.ToolCallPartEncoded)[] => {
    const calls = content.flatMap((block) =>
        decodeToolUse(block).pipe(
            Option.map(({ id, name, input }) => ({ type: 'tool-call' as const, id, name, params: input })),
            Option.toArray,
        ),
    );
    return [
        ...calls,
        {
            type: 'finish',
            reason: Array.isReadonlyArrayNonEmpty(calls) ? 'tool-calls' : 'stop',
            usage: {
                inputTokens: { uncached: usage.input_tokens, cacheRead: usage.cache_read_input_tokens, cacheWrite: usage.cache_creation_input_tokens, total: usage.input_tokens + usage.cache_read_input_tokens + usage.cache_creation_input_tokens },
                outputTokens: { total: usage.output_tokens, text: undefined, reasoning: undefined },
            },
        },
    ];
};

const toAnswered = Match.type<ModelForkResult>().pipe(
    Match.withReturnType<Effect.Effect<Answered, AiError.AiError>>(),
    Match.when({ isAnswered: true }, (answered) => Effect.succeed(answered)),
    Match.when({ reason: 'empty-reply' }, ({ usage }) => Effect.succeed({ isAnswered: true, text: '', usage })),
    Match.when({ reason: 'aborted' }, () => Effect.interrupt),
    Match.when({ reason: 'nothing-to-fork' }, () => Effect.fail(AiError.make({ module: 'ClaudeCode', method: 'model', reason: new AiError.InvalidUserInputError({ description: 'the conversation has no request to continue yet' }) }))),
    Match.when({ reason: 'api-error' }, ({ status, error }) => Effect.fail(AiError.make({ module: 'ClaudeCode', method: 'model', reason: status === null ? new AiError.InternalProviderError({ description: error }) : AiError.reasonFromHttpStatus({ status, description: error }) }))),
    Match.exhaustive,
);

const refuseChoice = ({ toolChoice, tools }: LanguageModel.ProviderOptions) => (toolChoice === 'auto' || Array.isReadonlyArrayEmpty(tools) ? Effect.void : Effect.fail(invalidRequest('Claude Code lets a model choose its tools alone')));
const mapRefusal = ({ message }: ModError) => invalidRequest(message);

const make = Effect.fnUntraced(function* (options: Partial<Omit<ModelCompleteRequest, 'prompt' | 'schema' | 'system' | 'tools'>> = {}) {
    const { model } = options;
    const engine = yield* Engine;
    const generate = Effect.fnUntraced(function* (request: LanguageModel.ProviderOptions) {
        yield* refuseChoice(request);
        const asked = toRequest(request);
        const { prompt } = asked;
        const answer: Effect.Effect<ModelForkResult, ModError> = Match.value(options).pipe(
            Match.when({ model: Match.string }, (named) => engine.model.complete({ ...asked, ...named })),
            Match.when({ from: Match.defined }, (continued) => engine.model.complete({ prompt, ...continued })),
            Match.orElse(({ effort }) => engine.model.fork({ prompt: toText(asked), ...(effort !== undefined && { effort }) })),
        );
        const result = yield* Effect.flatMap(Effect.mapError(answer, mapRefusal), (replied): Effect.Effect<Answered, AiError.AiError> => toAnswered(replied));
        return { ...result, text: request.responseFormat.type === 'json' && result.isSchemaApplied !== true ? readJson(result.text) : result.text };
    });
    const streamed = (request: LanguageModel.ProviderOptions): Stream.Stream<Response.StreamPartEncoded, AiError.AiError> =>
        model === undefined
            ? Stream.unwrap(Effect.map(generate(request), (result) => Stream.make<Response.StreamPartEncoded[]>({ type: 'text-delta', ...TEXT_PART, delta: result.text }, { type: 'text-end', ...TEXT_PART }, ...toFinish(result))))
            : Stream.unwrap(
                  Effect.as(
                      refuseChoice(request),
                      engine.model.stream({ ...toRequest(request), ...options, model }).pipe(
                          Channel.mapError(mapRefusal),
                          Channel.map(({ text }) => Array.of<Response.StreamPartEncoded>({ type: 'text-delta', ...TEXT_PART, delta: text })),
                          Channel.concatWith((result) => Channel.fromEffect(Effect.map(toAnswered(result), (answered) => Array.prepend<Response.StreamPartEncoded, Response.StreamPartEncoded>(toFinish(answered), { type: 'text-end', ...TEXT_PART })))),
                          Stream.fromChannel,
                      ),
                  ),
              );
    return yield* LanguageModel.make({
        codecTransformer: AnthropicStructuredOutput.toCodecAnthropic,
        generateText: (request) => Effect.map(generate(request), (result): Response.PartEncoded[] => [...(result.text === '' ? [] : [{ type: 'text' as const, text: result.text }]), ...toFinish(result)]),
        streamText: (request) => Stream.prepend<Response.StreamPartEncoded>([{ type: 'text-start', ...TEXT_PART }])(streamed(request)),
    });
});

const EngineLanguageModel = { make, layer: (options?: Parameters<typeof make>[0]) => Layer.effect(LanguageModel.LanguageModel, make(options)) };

// --- [EXPORTS] -------------------------------------------------------------------------

export { EngineLanguageModel };
