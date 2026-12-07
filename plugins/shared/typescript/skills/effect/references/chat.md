# [CHAT]

## [01]-[ROUTER_AND_HANDLERS]

`effect/chat` namespaces route chat operations, format Markdown, handle interactive components, and test adapters:

| [INDEX] | [NAMESPACE]       | [ROLE]                                                                                        |
| :-----: | :---------------- | :-------------------------------------------------------------------------------------------- |
|  [01]   | `Chat`            | Router service dispatching ops by `thread.platform` (`layer`, `withoutRetries`)               |
|  [02]   | `ChatAdapter`     | Adapter `Ops`, static `Descriptor`, `Registry`, `layer`, `checkMessageLength`, `retrySafe`    |
|  [03]   | `ChatError`       | Tagged error holding `platform`, `op`, `Retry`, redacted `detail`, unredacted `cause`         |
|  [04]   | `ChatEvent`       | Inbound events (`MessageCreated`, `ReactionAdded`, `ReactionRemoved`) and `dedupeKey`         |
|  [05]   | `ChatHandler`     | Consumer ingress service (`handle`, `layer`, `deliverSelf`, `NotAccepted`)                    |
|  [06]   | `ChatInteraction` | `ButtonClicked`, `SelectChanged`, `ModalSubmitted`, `CommandInvoked`, `Defer`, `followUp`     |
|  [07]   | `ChatMarkdown`    | Length-aware `post` splitting and `stream` delta flushing (`nativeStream` or throttled edits) |
|  [08]   | `ChatMessage`     | `ChatMessage`, `Attachment`, `ReplyTo`, author metadata                                       |
|  [09]   | `ChatThread`      | `ChatThread` (`platform`, `id`), `make`, `equals`, `toString`, `fromString`, `FromString`     |
|  [10]   | `ChatUi`          | `Button`, `LinkButton`, `Select`, `TextInput`, `SelectInput`, `Text`, `Action`, modals        |
|  [11]   | `ChatTest`        | Fake adapter `layer`, call log, `checkMessage`, `checkEvent`, `checkInteraction`, conformance |

Core contracts:
- `Chat.layer` provides `Chat` and an empty `ChatAdapter.Registry`; stack each platform adapter via `Layer.provideMerge`
- `chat.post(ChatThread.make(platform, id), { markdown })` checks length locally before calling platform APIs and notifies no mentions by default
- `Chat.withoutRetries` disables automatic adapter retries for calls needing explicit caller retry control
- `ChatMarkdown.post` splits long Markdown against `Descriptor.measure` and `limits.messageLength`
- `ChatMarkdown.stream(thread, deltas)` uses native streams when `nativeStream` holds, falling back to edits throttled at `limits.minWriteInterval`
- `ChatHandler.handle` delivers inbound events at least once; deduplicate with `ChatEvent.dedupeKey` and fail with `NotAccepted` to reject
- `NotAccepted` holds zero fields; log rejection reasons before raising it (`ChatHandler.layer` drops bot self-messages unless `deliverSelf: true`)
- `ChatInteraction.button`, `select`, `modal`, and `command` declare static identifiers bound by `group`
- Return `Defer` to meet 3-second acknowledgement deadlines and call `followUp` before `limits.followUpAge`

## [02]-[CAPABILITIES_AND_ERRORS]

`ChatError.Capability` defines static capability flags checked via `Descriptor.capabilities`; calling an unsupported op fails with `Unsupported`:
- Messaging and history: `edit`, `delete`, `fetchMessage`, `history`, `download`, `files`, `replyTo`, `nativeStream`
- Threads and users: `startThread`, `getThread`, `opener`, `getUser`
- Interactive UI and commands: `buttons`, `selects`, `modals`, `modalErrors`, `commands`, `ephemeral`

`ChatError` holds tagged reasons mapped to `Retry` (`retry`, `uncertain`, `denied`):

| [INDEX] | [REASON]              | [RETRY]                | [MEANING]                                                     |
| :-----: | :-------------------- | :--------------------- | :------------------------------------------------------------ |
|  [01]   | `RateLimited`         | `retry`                | Platform throttled request; holds optional `retryAfter`       |
|  [02]   | `Transport`           | `retry` or `uncertain` | `retry` before send, `uncertain` after send with no answer    |
|  [03]   | `PlatformUnavailable` | `retry` or `uncertain` | `retry` on reads, `uncertain` on writes                       |
|  [04]   | `Unknown`             | `uncertain`            | Unclassified failure; write outcome unknown, never retried    |
|  [05]   | `Unsupported`         | `denied`               | Missing capability named on reason                            |
|  [06]   | `NoAdapter`           | `denied`               | No adapter registered in `Registry` for `thread.platform`     |
|  [07]   | `Unauthenticated`     | `denied`               | Invalid or revoked credentials                                |
|  [08]   | `Forbidden`           | `denied`               | Missing scope, permission, or closed WhatsApp customer window |
|  [09]   | `NotFound`            | `denied`               | Absent channel, thread, message, or user                      |
|  [10]   | `TooLarge`            | `denied`               | Message, file, action count, or modal past descriptor limit   |
|  [11]   | `InvalidRequest`      | `denied`               | Platform rejected malformed request                           |
|  [12]   | `InvalidResponse`     | `denied`               | Platform response failed schema decode                        |

Error handling rules:
- `retrySafe` retries `'retry'` reasons alone and never retries `'uncertain'` writes
- `detail` holds redacted platform codes alone; `toJSON` omits unredacted `cause`
- `ChatError.fileRefused` (`'file_refused'`) on a `'denied'` reason guarantees no partial message posted
- `ChatError.interactionExpired` (`'interaction_expired'`) marks expired interaction tokens (`NotFound` on `openModal`)

## [03]-[ADAPTERS]

Platform adapter packages implement `ChatAdapter`:

| [INDEX] | [PACKAGE]               | [TRANSPORT]            | [CAPABILITIES]                                                                    |
| :-----: | :---------------------- | :--------------------- | :-------------------------------------------------------------------------------- |
|  [01]   | `@effect/chat-discord`  | Gateway, REST          | All except `nativeStream` and `modalErrors`                                       |
|  [02]   | `@effect/chat-slack`    | Webhook, Interactivity | All except `replyTo` (includes `nativeStream` and `modalErrors`)                  |
|  [03]   | `@effect/chat-teams`    | Webhook (RS256 JWT)    | Base `edit`, `delete`, `getThread`, `getUser`; opt-in threads, downloads, UI      |
|  [04]   | `@effect/chat-telegram` | Webhook or polling     | `edit`, `delete`, `replyTo`, `download`, `getThread`, `getUser`; opt-in files, UI |
|  [05]   | `@effect/chat-whatsapp` | Webhook (Meta Graph)   | `replyTo`, `files`, `download`, `getThread`, `opener`, `buttons`, `selects`       |

Adapter specifics:
- Provide `FetchHttpClient.RequestInit` with `{ redirect: 'manual' }` on Teams and Telegram to prevent redirects leaking tokens or secrets
- `@effect/chat-discord` exports `DiscordChat.layer`, `layerGateway`, `layerDispatchHook`, `layerGatewayInteractions`, and `commandRequests`
- `@effect/chat-slack` exports `SlackChat` (`SlackMetadata`, `metadata(message)`, `withPostOptions`, `SlackAttachFailed`) and `SlackWebApi`
- `@effect/chat-teams` validates Bot Framework RS256 JWTs (`serviceurl`, `msteams`, tenant) and gates opt-in capabilities on `unverified`
- `@effect/chat-telegram` exports `TelegramChat` (`secretHeader` in `CurrentRedactedNames`, `setWebhook`, `setCommands`) and `TelegramBotApi`
- `TelegramBotApi` exports `TelegramChatMigrated`
- `@effect/chat-whatsapp` exports `WhatsAppChat` (`outsideWindow`), `WhatsAppGraphApi`, and `WhatsAppUpdate` (`Alias`, `UserIdChanged`)
