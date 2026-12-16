# [AI]

## [01]-[TOOLS]

Tools are schema contracts, and one `Toolkit` binds their handlers for language models, MCP servers, and chat sessions:

```ts
import { Context, Effect, Schema } from 'effect';
import { LanguageModel, Tool, Toolkit } from 'effect/ai';

class Order extends Schema.Opaque<Order>()(Schema.Struct({ id: Schema.String, total: Schema.Finite })) {}
class NotFound extends Schema.TaggedError<NotFound>()('NotFound', {}) {}
class Orders extends Context.Service<Orders, { readonly find: (id: string) => Effect.Effect<Order, NotFound> }>()('@app/Orders') {}

const FindOrder = Tool.make('FindOrder', {
    description: 'Finds one order by id',
    parameters: Schema.Struct({ id: Order.fields.id }),
    success: Order,
    failure: NotFound,
    failureMode: 'return',
}).annotate(Tool.Readonly, true);

const Support = Toolkit.make(FindOrder);
const SupportLive = Support.toLayer(Orders.useSync(({ find }) => ({ FindOrder: ({ id }) => find(id) })));
const answer = (prompt: string) => LanguageModel.generateText({ prompt, toolkit: Support });
```

- `failureMode: 'return'` hands a declared failure to the model as a result, and `'error'` fails the call
- Domain schemas go in as they are, as the toolkit applies `Schema.toCodecJson` itself
- `Tool.dynamic` takes a schema or JSON Schema known at run time, and `Tool.providerDefined` a tool the provider runs
- `dependencies: [S]` names services that middleware or a transport provides for each call
- `execution: 'client'` leaves a call for the client to run, and `needsApproval` waits for `Prompt.toolApprovalResponsePart`
- `toModelOutput(result)` maps a result to model content, `context.modelOutput(parts)` overriding it for one call
- `context.preliminary(result)` streams interim results
- `McpSchema.InputRequired` in `failure` lets a handler pause a stateless MCP call
- `Toolkit.merge` joins toolkits, a later tool replacing one of the same name

Annotations tell providers and MCP clients how a tool behaves:
- `Tool.OpenWorld` reads `true` and `Tool.Destructive` the opposite of `Tool.Readonly` until set, so closed and additive tools state both
- `Tool.Idempotent` marks a safe repeat, `Tool.Title` the display title, and `Tool.Meta` the `_meta` object
- `Tool.Strict` `true` refuses excess keys, `false` sends `strict: false`, and unset it follows the provider

## [02]-[MODELS_AND_PROVIDERS]

Provider packages supply the model services:

| [INDEX] | [PACKAGE]                   | [PROVIDER]            | [SERVICES]                                                               |
| :-----: | :-------------------------- | :-------------------- | :----------------------------------------------------------------------- |
|  [01]   | `@effect/ai-anthropic`      | Anthropic             | `LanguageModel` with `AnthropicStructuredOutput`                         |
|  [02]   | `@effect/ai-openai`         | OpenAI                | `LanguageModel`, `DecisionModel`, `EmbeddingModel`, `TranscriptionModel` |
|  [03]   | `@effect/ai-openai-compat`  | OpenAI-compatible API | `LanguageModel`, `EmbeddingModel`                                        |
|  [04]   | `@effect/ai-openrouter`     | OpenRouter            | `LanguageModel`, `DecisionModel`, `TranscriptionModel`                   |
|  [05]   | `@effect/ai-amazon-bedrock` | Amazon Bedrock        | `LanguageModel`                                                          |
|  [06]   | `@effect/ai-cloudflare`     | Cloudflare Workers AI | `DecisionModel`                                                          |
|  [07]   | `@effect/ai-typesafe`       | TypeSafe              | `DecisionModel`                                                          |

Calls and sessions:
- `LanguageModel.generateText` runs tool calls through `toolkit`, with `toolChoice` typed to its names
- `disableToolCallResolution: true` returns the calls, and `toolCallValidation: 'deferred'` leaves their parameters undecoded
- `LanguageModel.generateObject({ prompt, schema })` decodes `response.value`, or an `Option` under `allowEmpty: true`
- Output that breaks its schema fails `AiError` with `StructuredOutputError`, and `error.isRetryable` and `error.retryAfter` drive a retry
- `Chat.fromPrompt` holds a session, and `Chat.layerPersisted({ storeId })` saves it after each turn
- `chat.streamText({ maxSteps })` loops tool rounds until none is called or `maxSteps` ends
- `Model.make(provider, name, layer)` names a model for `ExecutionPlan` steps across providers
- `EmbeddingModel.make({ embedMany, batchKey })` batches `embed` calls by `batchKey`, which returns every service `embedMany` reads
- `TranscriptionModel.transcribe` takes a recording, and `transcribeLive` a `pcm16`, `mulaw`, or `alaw` stream at the model's own sample rate
- `WorkloadIdentity` supplies identity tokens, `Tokenizer` counts tokens, and `Telemetry` adds GenAI attributes to spans

## [03]-[AG_UI_AND_SKILLS]

`AgUiServer.layerHttp({ path, agent })` serves Agent-User Interaction runs on `HttpRouter`:
- `AgUi.toPrompt(input)` converts a run to a `Prompt`, and keeps system messages of a client only under `trustClientInstructions`
- `AgUi.fromStreamParts` maps `streamText` parts to text, tool call, and reasoning events
- `AgUi.withRunLifecycle({ threadId, runId })` opens and closes the run, and turns a stream failure into `RUN_ERROR`

`Skill` holds an Agent Skill as data (`frontmatter`, `instructions`, `files`):
- `Skill.fromFiles(fileMap)` decodes a folder and fails with `IllegalArgumentError`, and `Skill.toFiles(skill)` writes it back
- `Skill.make` builds one in code, and throws on invalid frontmatter or a path outside the skill

## [04]-[DECISIONS]

`Decision.make` asks typed questions about one input in a single model call:

```ts
import { Schema } from 'effect';
import { Decision, DecisionModel } from 'effect/ai';

const Triage = Decision.make({
    input: Schema.Struct({ body: Schema.String }),
    decisions: {
        topic: Decision.classify({ instructions: 'Topic of the message', criteria: { billing: 'Charges and refunds', bug: 'Broken behavior' } }),
    },
});
const triage = (body: string) => DecisionModel.decideSettled(Triage, { input: { body } });
```

- `Decision.rate` orders levels, `Decision.probability` returns a calibrated probability, and `Decision.locate` a box in a `Decision.Image`
- `DecisionModel.decideSettled` returns a `Result` per key, failing a key with `Missing`, `Refused`, `NoDistribution`, or `Invalid`
- `DecisionModel.decide` fails at the first unanswered key
- Providers opt in to image input by `supportsImages` and to `Decision.locate` by `supportsLocate`
