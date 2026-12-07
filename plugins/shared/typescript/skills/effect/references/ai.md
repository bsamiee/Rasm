# [AI]

## [01]-[TOOLS]

Tools are schema contracts bound to handlers inside one `Toolkit` shared across `LanguageModel`, `McpServer`, and `effect/ai/Chat`. `Toolkit` encodes and decodes arguments and results via `Schema.toCodecJson`, declaring unwrapped domain schemas:
- `Tool.make` defaults `parameters` to `Tool.EmptyParams`, `success` to `Schema.Void`, `failure` to `Schema.Never`, and `failureMode` to `'error'`
- `Tool.dynamic` accepts a runtime Effect schema or raw JSON Schema, defaulting `success` to `Schema.Unknown`
- `Tool.providerDefined({ id, customName, providerName })(args)` declares provider-executed tools; `requiresHandler: true` adds a local handler
- `failureMode: 'return'` returns declared handler failures as tool results while undeclared errors fail execution
- `dependencies: [S]` declares per-request services supplied by middleware or transports to the handler
- `execution: 'client'` leaves client-run tools unresolved without handlers; `needsApproval` pauses until `Prompt.toolApprovalResponsePart`
- `toModelOutput(result)` maps typed results to model content parts; `context.modelOutput(parts)` overrides them per call keeping `result` typed
- `context.preliminary(result)` streams interim updates during long-running tool handlers
- Declaring `McpSchema.InputRequired` in `failure` lets toolkit handlers pause stateless MCP calls by failing with `InputRequired`
- `Toolkit.merge` combines toolkits with later tools overriding matching names; `kit.toLayer(kit.of({ ... }))` binds handlers

Annotations communicate behavior to providers and MCP clients; combine them in one call with `annotateMerge`:
- `Tool.Readonly` and `Tool.Idempotent` default `false`, `Tool.OpenWorld` defaults `true`, and unset `Tool.Destructive` lists as `!Readonly`
- `Tool.Title` sets display titles and `Tool.Meta` attaches `_meta`; `Tool.getDescription` falls back to `parameters` description annotations
- `Tool.Strict` `true` enforces `additionalProperties: false` on MCP and rejects excess keys (raw JSON Schema tools die at registration)
- `Tool.Strict` `undefined` defers to providers and `false` sends `strict: false`

## [02]-[MODELS_AND_PROVIDERS]

Provider packages implement `LanguageModel`, `EmbeddingModel`, `TranscriptionModel`, and `DecisionModel`:

| [INDEX] | [PACKAGE]                   | [PROVIDER]            | [SERVICES]                                              |
| :-----: | :-------------------------- | :-------------------- | :------------------------------------------------------ |
|  [01]   | `@effect/ai-anthropic`      | Anthropic             | `LanguageModel` with `AnthropicStructuredOutput`        |
|  [02]   | `@effect/ai-openai`         | OpenAI                | `LanguageModel`, `EmbeddingModel`, `TranscriptionModel` |
|  [03]   | `@effect/ai-openai-compat`  | OpenAI-compatible API | Generic OpenAI-compatible `LanguageModel`               |
|  [04]   | `@effect/ai-openrouter`     | OpenRouter            | Multi-vendor routing `LanguageModel`                    |
|  [05]   | `@effect/ai-amazon-bedrock` | Amazon Bedrock        | AWS Bedrock `LanguageModel`                             |
|  [06]   | `@effect/ai-cloudflare`     | Cloudflare Workers AI | `DecisionModel`                                         |
|  [07]   | `@effect/ai-typesafe`       | TypeSafe              | `DecisionModel`                                         |

Model execution rules:
- `LanguageModel.generateText({ prompt, toolkit, toolChoice })` resolves tool calls through `toolkit` with `toolChoice` typed to tool names
- `disableToolCallResolution: true` returns raw tool calls; `toolCallValidation: 'deferred'` leaves call parameters as `unknown`
- `LanguageModel.generateObject({ prompt, schema, allowEmpty })` decodes `response.value` (`Option.none()` when `allowEmpty: true` on empty output)
- Invalid structured output fails `AiError` with reason `StructuredOutputError`; `LanguageModel.streamText` emits `Response.StreamPart` unions
- Import AI sessions via subpath `import * as AiChat from 'effect/ai/Chat'` when used beside `effect/chat`
- `AiChat.empty` and `AiChat.fromPrompt` hold session history; `AiChat.layerPersisted({ storeId })` provides `Persistence` saved per turn
- `chat.streamText({ maxSteps })` loops tool rounds until no tool call appears, execution stops incomplete, calls stay unresolved, or `maxSteps` ends
- `Model.make(provider, name, layer)` wraps a provider model layer for `ExecutionPlan` fallback across providers
- `error.isRetryable` and `error.retryAfter` are instance getters on `AiError` (`RateLimitError` is retryable)
- `EmbeddingModel.make({ embedMany, batchKey })` batches `embed` calls per `batchKey(context)`; return every service `embedMany` reads in `batchKey`
- `TranscriptionModel.transcribe({ audio, language })` transcribes `base64`, `Uint8Array`, or `URL` recordings into `text`, `segments`, and usage
- `TranscriptionModel.transcribeLive` streams `pcm16`, `mulaw`, or `alaw` audio without resampling, failing `InvalidUserInputError` on mismatch
- `WorkloadIdentity` attaches identity tokens, `Tokenizer` counts tokens, `ResponseIdTracker` tracks response ids, and `Telemetry` emits GenAI spans

## [03]-[AG_UI_AND_SKILLS]

`AgUi`, `AgUiSchema`, and `AgUiServer` serve Agent-User Interaction streams over HTTP:
- `AgUi.toPrompt(input, { trustClientInstructions })` converts run inputs to `Prompt`, dropping client system/context unless trusted
- `AgUi.fromStreamParts` maps `streamText` parts to `TEXT_MESSAGE_*`, `TOOL_CALL_*`, `TOOL_CALL_RESULT`, and reasoning events
- `AgUi.withRunLifecycle({ threadId, runId })` emits `RUN_STARTED`/`RUN_FINISHED`, closes open spans, and maps stream failures to `RUN_ERROR`
- `AgUiServer.layerHttp({ path, agent })` mounts the streaming HTTP endpoint on `HttpRouter`

`Skill` (`effect/ai/Skill`) models Agent Skill bundles as plain data (`Frontmatter`, markdown `instructions`, and relative-path `files`):
- `Skill.fromFiles(fileMap)` parses and validates `SKILL.md` YAML frontmatter and supporting files, failing `IllegalArgumentError` on bad input
- `Skill.toFiles(skill)` serializes frontmatter as JSON-safe YAML beside supporting files for round-trip fidelity
- `Skill.make({ frontmatter, instructions, files })` builds validated skills synchronously, throwing on invalid frontmatter or unsafe paths

## [04]-[DECISIONS]

`Decision.make({ input, decisions })` declares typed questions over one schema-validated input answered in one `DecisionModel` call:
- `Decision.classify({ instructions, criteria })` maps labels to descriptions; `Decision.rate` defines ordered rating levels (throwing if empty)
- `Decision.probability` asks for calibrated probabilities; `Decision.locate({ instructions, image })` locates a box over `Decision.Image`
- `DecisionModel.decideSettled(definition, { input })` returns per-key `Result` values with probabilities and weighted ratings
- `decideSettled` fails only on encoding or provider errors; unanswered keys hold `Missing`, `Refused`, `NoDistribution`, or `Invalid`
- `DecisionModel.decide` fails on the first unanswered key, mapping refusals to `ContentPolicyError`
- Providers supporting image inputs or `Decision.locate` build with `supportsImages` and `supportsLocate`
