# [EFFECT_CHAT]

Platform-neutral chat runtime, 18 capabilities, 12 error reasons, 5 platform adapters, conformance testing, and `@rasm/chat` SDK over `effect/chat` 4.2.1.

## [01]-[CORE_NAMESPACES]

`effect/chat` exports 11 namespaces:

| [INDEX] | [NAMESPACE]       | [ROLE]                                                                                          |
| :-----: | :---------------- | :---------------------------------------------------------------------------------------------- |
|  [01]   | `Chat`            | Service routing ops by `thread.platform` (`layer`, `withoutRetries`)                            |
|  [02]   | `ChatAdapter`     | Adapter `Ops`, static `Descriptor`, `Registry`, `layer`, `checkMessageLength`, `retrySafe`      |
|  [03]   | `ChatError`       | Tagged error carrying platform, op, `Retry`, redacted `detail`, unredacted `cause`              |
|  [04]   | `ChatEvent`       | Inbound events (`MessageCreated`, `ReactionAdded`, `ReactionRemoved`) and `dedupeKey`           |
|  [05]   | `ChatHandler`     | Consumer ingress service (`handle`, `layer`, `deliverSelf`, `NotAccepted`)                      |
|  [06]   | `ChatInteraction` | `ButtonClicked`, `SelectChanged`, `ModalSubmitted`, `CommandInvoked`, `Defer`, `followUp`       |
|  [07]   | `ChatMarkdown`    | Length-aware `post` splitting and `stream` delta flushing (`nativeStream` or edit fallback)     |
|  [08]   | `ChatMessage`     | `ChatMessage`, `Attachment`, `ReplyTo`, author metadata                                         |
|  [09]   | `ChatThread`      | `ChatThread` (`platform`, `id`), `make`, `equals`, `toString`, `fromString`, `FromString`       |
|  [10]   | `ChatUi`          | `Button`, `LinkButton`, `Select`, `TextInput`, `SelectInput`, `Text`, `Action`, modals          |
|  [11]   | `ChatTest`        | Fake adapter `layer`, call log, `checkMessage`, `checkEvent`, `checkInteraction`, `conformance` |

Core contracts:
- `ChatHandler.handle` operates at-least-once; deduplicate inbound deliveries with `ChatEvent.dedupeKey` and fail with `NotAccepted` to refuse
- `NotAccepted` holds no fields; log failure details before raising it (Slack returns HTTP 503 for redelivery, Discord drops it)
- `ChatHandler.layer` drops bot self-messages unless `deliverSelf: true` and wraps each event in a `ChatHandler.handle` span and `Scope`
- `ChatInteraction` replies meet 3-second ACK deadlines; return `Defer` for slow work and call `followUp` before `limits.followUpAge`
- `ChatMarkdown.stream` uses native streams when `capabilities.has("nativeStream")` holds, else throttled edits at `limits.minWriteInterval`
- `ChatTest.conformance` runs rule-stable adapter checks (ops, limits, retries, `unsupported/*`) on live `Clock`
- Oxlint blocks `effect/chat/internal/*`; disable automatic adapter retries with `Chat.withoutRetries`

## [02]-[CAPABILITIES_AND_ERRORS]

`ChatError.Capability` defines 18 static capability flags checked via `Descriptor.capabilities` before calling platform ops:
- Messaging and history: `edit`, `delete`, `fetchMessage`, `history`, `download`, `files`, `replyTo`, `nativeStream`
- Threads and users: `startThread`, `getThread`, `opener`, `getUser`
- Interactive UI and commands: `buttons`, `selects`, `modals`, `modalErrors`, `commands`, `ephemeral`

`ChatError` holds one of 12 tagged reasons mapped to 3-way `Retry` (`retry`, `uncertain`, `denied`):

| [INDEX] | [REASON]              | [RETRY]                | [MEANING]                                                       |
| :-----: | :-------------------- | :--------------------- | :-------------------------------------------------------------- |
|  [01]   | `RateLimited`         | `retry`                | Platform throttled request; carries optional `retryAfter`       |
|  [02]   | `Transport`           | `retry` or `uncertain` | `retry` before send, `uncertain` after send with no answer      |
|  [03]   | `PlatformUnavailable` | `retry` or `uncertain` | `retry` on reads, `uncertain` on writes                         |
|  [04]   | `Unknown`             | `uncertain`            | Unclassified failure; write outcome unknown, never auto-retried |
|  [05]   | `Unsupported`         | `denied`               | Missing capability named on error                               |
|  [06]   | `NoAdapter`           | `denied`               | No adapter registered in `Registry` for `thread.platform`       |
|  [07]   | `Unauthenticated`     | `denied`               | Invalid or expired credentials                                  |
|  [08]   | `Forbidden`           | `denied`               | Missing scope, permission, or closed WhatsApp customer window   |
|  [09]   | `NotFound`            | `denied`               | Missing channel, thread, message, or user                       |
|  [10]   | `TooLarge`            | `denied`               | Message, file, action count, or modal exceeded descriptor cap   |
|  [11]   | `InvalidRequest`      | `denied`               | Platform rejected malformed arguments                           |
|  [12]   | `InvalidResponse`     | `denied`               | Platform response failed schema decode                          |

`ChatError` redaction and constants:
- `detail` holds only redacted platform codes (never text, file names, or ids); `toJSON` omits unredacted `cause`
- `ChatError.fileRefused` (`"file_refused"`) on a `denied` reason guarantees no partial message remained posted
- `ChatError.interactionExpired` (`"interaction_expired"`) flags expired command or interaction tokens

## [03]-[PLATFORM_ADAPTERS]

Five `@effect/chat-*@4.2.1` packages implement `ChatAdapter` (`@effect/chat-discord` pairs with `dfx@1.1.2`):

| [INDEX] | [PACKAGE]               | [TRANSPORT]            | [CAPABILITIES]                                                                  |
| :-----: | :---------------------- | :--------------------- | :------------------------------------------------------------------------------ |
|  [01]   | `@effect/chat-discord`  | `dfx` Gateway, REST    | 16 (all except `nativeStream`, `modalErrors`)                                   |
|  [02]   | `@effect/chat-slack`    | Webhook, Interactivity | 17 (all except `replyTo`; has `nativeStream`, `modalErrors`)                    |
|  [03]   | `@effect/chat-teams`    | Webhook (RS256 JWT)    | Base `edit`, `delete`, `getThread`, `getUser`; opt-in threads, downloads, UI    |
|  [04]   | `@effect/chat-telegram` | Webhook or polling     | Base `edit`, `delete`, `replyTo`, `download`, `getThread`, `getUser`; opt-in UI |
|  [05]   | `@effect/chat-whatsapp` | Webhook (Meta Graph)   | 7 (`replyTo`, `files`, `download`, `getThread`, `opener`, `buttons`, `selects`) |

Adapter specifics and operational traps:
- `@effect/chat-teams` and `@effect/chat-telegram` send with `redirect: "manual"` and refuse an answer from another URL
- `@effect/chat-teams` admits an activity's `serviceUrl` only on a host `Cloud.connectorHosts` lists
- `@effect/chat-discord` exports `DiscordChat.layer`, `layerGateway`, `layerDispatchHook`, `layerGatewayInteractions`, and `commandRequests`
- `@effect/chat-slack` exports `SlackAttachFailed` on partial upload failures, `withPostOptions({ metadata })`, and `SlackWebApi`
- `@effect/chat-teams` validates Bot Framework RS256 JWTs (`serviceurl`, `msteams`, tenant) and gates opt-in capabilities on `unverified`
- `@effect/chat-telegram` exports `secretHeader` (add to `Headers.CurrentRedactedNames`), `setWebhook`, `setCommands`, and `TelegramChatMigrated`
- `@effect/chat-whatsapp` exports `outsideWindow` (`"graph_131047"`) for 24-hour customer windows and `WhatsAppUpdate` (`Alias`, `UserIdChanged`)

## [04]-[RASM_CHAT_SDK]

`@rasm/chat` (`libs/typescript/messaging/chat/`) supplies operational ingress, thread serialization, AI streaming, and platform layers (one export per module):

| [INDEX] | [SUBPATH]              | [EXPORT]                                                                                   |
| :-----: | :--------------------- | :----------------------------------------------------------------------------------------- |
|  [01]   | `./errors`             | `ChatRuntimeError` (5 tagged reasons: store, tenant, expiry, window, capability)           |
|  [02]   | `./ingress`            | `Ingress` (handler metrics on the `ChatHandler.handle` span, refusal as `NotAccepted`)     |
|  [03]   | `./threads`            | `ThreadRunner` (per-thread `Semaphore(1)`, stop latch, deferred command guard)             |
|  [04]   | `./routing`            | `TenantRouter` (`LayerMap` of `Chat.layer` per `TenantKey`, tenant from adapter `parts`)   |
|  [05]   | `./bridge`             | `Bridge` (`hydratePrompt`, `streamReply`, `degradeContent`, `Bridge.Approval`)             |
|  [06]   | `./platforms/discord`  | `Discord` (Workers Ed25519 Interactions via `Scheme.discord`, shard watchdog, state store) |
|  [07]   | `./platforms/slack`    | `Slack` (idempotent posting, attach-failure orphan cleanup, webhook endpoints)             |
|  [08]   | `./platforms/teams`    | `Teams` (`Egress` pinned to the `TeamsChat.Cloud` hosts, public addresses alone)           |
|  [09]   | `./platforms/telegram` | `Telegram` (`Egress` pinned to the Bot API host, redacted `secretHeader`, migration store) |
|  [10]   | `./platforms/whatsapp` | `WhatsApp` (24-hour customer window + `sendTemplate`, phone/BSUID alias directory)         |

Platform layers read settings and pin egress:
- `loadConfig` reads `<platform>.<key>` paths (`slack.botToken`), which a root `ConfigProvider.constantCase` reads as `SLACK_BOT_TOKEN`
- Telegram's configured `apiUrl` pins its own host with private addresses allowed, as `TelegramChat` documents it as privileged configuration
