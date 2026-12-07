# [EFFECT_AI]

Language, embedding, transcription, and decision models, tools, MCP, AG-UI, skills, telemetry, and 7 provider packages over `effect/ai` 4.2.1.

## [01]-[CORE_MODULES]

`effect/ai` exports 29 modules grouped by model contracts, agent state, protocol servers, and instrumentation:

| [INDEX] | [GROUP]       | [MODULES]                                                                                     |
| :-----: | :------------ | :-------------------------------------------------------------------------------------------- |
|  [01]   | Models        | `LanguageModel`, `EmbeddingModel`, `TranscriptionModel`, `Decision`, `DecisionModel`, `Model` |
|  [02]   | Tools         | `Tool`, `Toolkit`, `OpenAiStructuredOutput`, `AnthropicStructuredOutput`                      |
|  [03]   | Conversations | `Chat`, `Prompt`, `Response`, `ResponseIdTracker`, `Tokenizer`, `IdGenerator`                 |
|  [04]   | MCP           | `McpServer`, `McpClient`, `McpClientError`, `McpProtocol`, `McpSchema`, `McpTest`             |
|  [05]   | AG-UI         | `AgUi`, `AgUiSchema`, `AgUiServer`                                                            |
|  [06]   | Governance    | `Skill`, `WorkloadIdentity`, `Telemetry`, `AiError`                                           |

Module contracts:
- Alias `Chat` from `effect/ai` as `AiChat` when importing alongside `effect/chat` (`import { Chat as AiChat } from "effect/ai"`)
- `LanguageModel` runs text, structured object, and streaming (`Response.StreamPart`) generation; `Prompt` models turns and tool approvals
- `Decision` and `DecisionModel` run schema-checked `Classify`, `Rate`, `Probability`, and `Locate` (`BoundingBox`) via `decide`/`decideSettled`
- `Tool` and `Toolkit` declare schema-typed callable tools with handler layers, approval metadata, and structured output codecs
- `Skill` (`Frontmatter`, `make`, `toFiles`) packages agent skill definitions registerable via `McpServer.registerSkill`
- `WorkloadIdentity` attaches workload identity tokens to provider requests, and `Telemetry` emits OpenTelemetry GenAI semantic spans
- `AgUi`, `AgUiSchema`, and `AgUiServer` implement the Agent-User Interaction streaming event protocol over HTTP

## [02]-[MCP_PROTOCOL]

`McpServer` and `McpClient` implement Model Context Protocol transports and protocol adapters:

| [INDEX] | [ADAPTER]     | [VERSION]      | [MODE]                                                   |
| :-----: | :------------ | :------------- | :------------------------------------------------------- |
|  [01]   | `v2026_07_28` | `"2026-07-28"` | Stateless (`StatelessRuntimeDescriptor`), request-scoped |
|  [02]   | `v2025_11_25` | `"2025-11-25"` | Stateful (`StatefulRuntimeDescriptor`)                   |
|  [03]   | `v2025_06_18` | `"2025-06-18"` | Stateful (`StatefulRuntimeDescriptor`)                   |
|  [04]   | `v2025_03_26` | `"2025-03-26"` | Stateful (`StatefulRuntimeDescriptor`)                   |

`McpServer` features:
- `McpServer.layerHttp` mounts Streamable HTTP on `HttpRouter`; `layerHttpRequestScoped` runs stateless `v2026_07_28` handlers per request
- `McpServer.layerStdio` installs stdio NDJSON-RPC transport; `McpTest` exercises servers in memory
- `McpServer.toolSource` and `registerToolSource` supply dynamic tool catalogs evaluated per request alongside static `registerToolkit` registrations
- `McpServer.middleware` and `visibility` filter `tools/list`, `tools/call`, `resources/read`, `prompts/get`, and `skills/list` per caller
- `McpServer.registerResource`, `registerSkill`, and `CacheHints` expose resources, templates, completions, and skill bundles

## [03]-[PROVIDER_PACKAGES]

Seven `@effect/ai-*@4.2.1` provider packages sit in `pnpm-workspace.yaml`:

| [INDEX] | [PACKAGE]                   | [PROVIDER]            | [ROLE]                                                         |
| :-----: | :-------------------------- | :-------------------- | :------------------------------------------------------------- |
|  [01]   | `@effect/ai-anthropic`      | Anthropic             | Claude `LanguageModel` and structured output provider          |
|  [02]   | `@effect/ai-openai`         | OpenAI                | OpenAI `LanguageModel`, `EmbeddingModel`, `TranscriptionModel` |
|  [03]   | `@effect/ai-openai-compat`  | OpenAI-compatible API | Generic OpenAI-compatible endpoint adapter                     |
|  [04]   | `@effect/ai-openrouter`     | OpenRouter            | Multi-vendor routing over OpenRouter API                       |
|  [05]   | `@effect/ai-amazon-bedrock` | Amazon Bedrock        | AWS Bedrock model integration                                  |
|  [06]   | `@effect/ai-cloudflare`     | Cloudflare Workers AI | Cloudflare Workers AI `DecisionModel` provider                 |
|  [07]   | `@effect/ai-typesafe`       | TypeSafe              | TypeSafe `DecisionModel` provider                              |
