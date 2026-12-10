# [CHAT]

## [01]-[ROUTER_AND_HANDLERS]

One handler serves every platform, and interactions decode to the definition that created them:

```ts
import { Effect, Match, Schema } from 'effect';
import { Chat, type ChatEvent, ChatHandler, ChatInteraction } from 'effect/chat';

const Approve = ChatInteraction.button('approve', { label: 'Approve', value: Schema.String });
const ActionsLive = ChatInteraction.group(Approve).toLayer({
    approve: ({ value }) => Effect.as(Effect.log('approved', value), ChatInteraction.ack),
});
const RepliesLive = ChatHandler.layer(
    Match.type<ChatEvent.ChatEvent>().pipe(
        Match.tag('MessageCreated', ({ message, thread }) =>
            Chat.Chat.use((chat) => chat.post(thread, { markdown: message.text, actions: [Approve.of(message.id)] })).pipe(
                Effect.mapError(() => new ChatHandler.NotAccepted()),
                Effect.asVoid,
            ),
        ),
        Match.orElse(() => Effect.void),
    ),
);
```

`effect/chat` gives each role a namespace:

| [INDEX] | [NAMESPACE]       | [ROLE]                                                                           |
| :-----: | :---------------- | :------------------------------------------------------------------------------- |
|  [01]   | `Chat`            | Operations routed by `thread.platform`                                           |
|  [02]   | `ChatAdapter`     | Operations of one platform, its `Descriptor` limits and capabilities, `Registry` |
|  [03]   | `ChatEvent`       | `MessageCreated`, `ReactionAdded`, `ReactionRemoved`, `StopRequested`            |
|  [04]   | `ChatHandler`     | Consumer of events, `NotAccepted` refusing one                                   |
|  [05]   | `ChatInteraction` | Buttons, selects, modals, and commands with typed values, joined by `group`      |
|  [06]   | `ChatMarkdown`    | Long posts split at platform limits, deltas streamed into one message            |
|  [07]   | `ChatMessage`     | Messages, attachments, replies, authors                                          |
|  [08]   | `ChatThread`      | Platform and id, with `FromString` codec                                         |
|  [09]   | `ChatUi`          | Plain components of a message or modal                                           |
|  [10]   | `ChatTest`        | Fake adapter with a call log, and conformance checks                             |

- `Chat.layer` starts with an empty `ChatAdapter.Registry`, and each platform adapter joins by `Layer.provideMerge`
- `chat.post` checks message length before the platform call, and notifies no mention
- `Chat.withoutRetries` leaves a call's retries to its caller
- `ChatMarkdown.post` splits by `Descriptor.measure`, and `ChatMarkdown.stream(thread, deltas)` streams natively or edits at `limits.minWriteInterval`
- Platforms deliver an event at least once, so handlers drop repeats by `ChatEvent.dedupeKey`
- `NotAccepted` holds no reason, so a handler logs its own before failing
- `ChatHandler.layer` drops a bot's own messages unless `deliverSelf: true`
- Commands slower than the platform's acknowledgement return `ChatInteraction.defer`, and follow up before `limits.followUpAge`

## [02]-[CAPABILITIES_AND_ERRORS]

`Descriptor.capabilities` lists what an adapter supports, and any other operation fails with `Unsupported`:
- Messages: `edit`, `delete`, `fetchMessage`, `history`, `download`, `files`, `replyTo`, `nativeStream`
- Threads and users: `startThread`, `getThread`, `opener`, `getUser`
- Interface: `buttons`, `selects`, `modals`, `modalErrors`, `commands`, `ephemeral`

`ChatError.retry` states what a reason allows, `uncertain` marking a write whose outcome is unknown:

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

- `ChatAdapter.retrySafe` repeats `retry` reasons alone
- `detail` holds the platform's code, and `toJSON` leaves out `cause`, which holds raw content
- `ChatError.fileRefused` as `detail` means no part of the message was posted
- `ChatError.interactionExpired` marks an interaction past its token

## [03]-[ADAPTERS]

Platform adapter packages implement `ChatAdapter`:

| [INDEX] | [PACKAGE]               | [TRANSPORT]            | [CAPABILITIES]                                                                    |
| :-----: | :---------------------- | :--------------------- | :-------------------------------------------------------------------------------- |
|  [01]   | `@effect/chat-discord`  | Gateway, REST          | All except `nativeStream` and `modalErrors`                                       |
|  [02]   | `@effect/chat-slack`    | Webhook, Interactivity | All except `replyTo` (includes `nativeStream` and `modalErrors`)                  |
|  [03]   | `@effect/chat-teams`    | Webhook (RS256 JWT)    | Base `edit`, `delete`, `getThread`, `getUser`; opt-in threads, downloads, UI      |
|  [04]   | `@effect/chat-telegram` | Webhook or polling     | `edit`, `delete`, `replyTo`, `download`, `getThread`, `getUser`; opt-in files, UI |
|  [05]   | `@effect/chat-whatsapp` | Webhook (Meta Graph)   | `replyTo`, `files`, `download`, `getThread`, `opener`, `buttons`, `selects`       |

- Teams and Telegram take `FetchHttpClient.RequestInit` with `{ redirect: 'manual' }`, as a redirect would carry their token
- `DiscordChat.layerGateway` reads events from the gateway, and `commandRequests` builds command registrations
- `SlackChat.metadata(message)` and `withPostOptions` reach Slack fields, `SlackWebApi` every method
- `TeamsChat` verifies Bot Framework tokens, and enables capabilities not yet verified by `unverified`
- `TelegramChat.setWebhook` and `setCommands` configure a bot, and `TelegramBotApi.TelegramChatMigrated` names a group's new id
- `WhatsAppChat.outsideWindow` detects a closed customer window, and `WhatsAppUpdate` reports a changed user id
