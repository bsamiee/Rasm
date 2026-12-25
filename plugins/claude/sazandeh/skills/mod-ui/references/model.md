# [ASKS_AND_CHANNELS]

Everything a mod draws reaches the person alone, and the model reads only hook answers and the messages a mod sends. Template `templates/ask.ts` holds one decision asked before a tool call, its refusal text, and a tree above the dialog.

## [01]-[ASK]

`Ui.ask(question)` from `@rasm/claude-mods/session/ui` opens the engine's AskUserQuestion dialog and answers the plugin alone:
- `question` is the dialog's text, `header` its chip of at most 12 characters, `multiSelect` optional
- `options` is a tuple of 2 to 4 `{ label, description?, preview? }`
- `Answer.$match` from `@rasm/claude-mods/session/answer` folds each case:
  - `Picked` (`labels`, `other`, `notes`), `Other` (`text`, `notes`), `Noted` (`notes`), `Declined`
- Engines list `Type something.` (answering `Other`) and `Chat about this` (answering `Declined`) under the options
- Terminal single-select questions holding a `preview` drop `Type something.`, and notes on `n` answer `Picked` or `Noted`
- Refusals the hook returns draw as `⎿ Error: <deny>` on the call row
- `ui.ask(...).pipe(Effect.timeoutOption(<duration>))` takes the dialog down when its moment passed, as interruption aborts the call
- `Declined` answers a dismissal, a refused call, and a question answered in chat, and a dialog that failed fails with `ModError`
- Sessions where nobody can be asked (`-p` with no surface) fail with `ModError` reason `Denied`, never `Declined`
- Hooks fold every arm, and `.catch` on the registration refuses the call where the ask failed, as in `templates/ask.ts`
- Asks run from a hook, a press, or a forked fiber alike
- Answers that hold for later calls (a host, a folder) go in the mod's own service, so the person decides once
- Answers reach the model only through a channel the hook then uses: a `deny` naming what the person chose, or `next(e)` running the call
- `render.AskUserQuestion` decorates the dialog with the evidence (`Box[evidence, next()]`), in at most 12 rows on the terminal and 48 elsewhere
- Every plugin's and the model's dialogs raise `AskUserQuestion`, so the row matches `e.props.questions` against the mod's own questions

## [02]-[MESSAGES]

Each call sends one message, picked by who reads it, how long it lasts, and whether it interrupts:

| [INDEX] | [CALL]                                        | [READER] | [LIFETIME]                               | [USE_WHEN]                                    |
| :-----: | :-------------------------------------------- | :------- | :--------------------------------------- | :-------------------------------------------- |
|  [01]   | `Engine.ui.toast(text, options)`              | Person   | 4 s, hover holds, click removes          | Outcome nobody acts on                        |
|  [02]   | `Engine.ui.notify(text, { key })`             | Person   | OS banner until `cancelNotify(key)`      | Ask or alarm for a person who may be away     |
|  [03]   | `Ui.band(group, rows)`                        | Person   | Until the group's rows go                | Row the person presses, one notification each |
|  [04]   | `Engine.ui.log(text)`                         | Person   | Transcript row, debug log with no screen | Outcome worth scrolling back to               |
|  [05]   | `Engine.session.append({ message, agentId })` | Model    | Next request of its loop                 | Fact for an agent, busy or idle               |
|  [06]   | `Engine.prompt.submit({ text })`              | Model    | Starts a turn, queued behind a busy one  | Work the main loop must start now             |
|  [07]   | `Engine.session.send({ to, text })`           | Model    | Queue or inbox of its recipient          | Message to another agent or session           |

- `Engine.ui.toast(undefined, { key })` takes a toast back by its key
- `Engine.ui.notify` answers `isSent: false` with a `reason` where no channel takes it, as the `auto` channel does under Zellij
- `Engine.session.append` goes to the main loop without an `agentId`, and its rows never show as typed
- `Engine.session.send` settles once the message is queued, never once it is read
- Refused sends and dropped prompts fail with `ModError` reason `Denied`
- Toasts outside fullscreen draw as one notification-bar line, and a shown `holdToasts` pane queues them undrawn

## [03]-[MODEL_CHANNELS]

Hook answers the model reads, each with what the screen shows of it:

| [INDEX] | [CHANNEL]                      | [SCREEN]                              | [MODEL_READS]                              |
| :-----: | :----------------------------- | :------------------------------------ | :----------------------------------------- |
|  [01]   | `tool.call` `{ deny }`         | Errored result row with the deny text | Tool error result                          |
|  [02]   | `tool.call` `{ result }`       | Drawn as the tool's own result        | Tool result                                |
|  [03]   | `context` on a result          | Nothing                               | Text after the output                      |
|  [04]   | `tool.check` reason            | Dialog text on an ask                 | Reason on a deny                           |
|  [05]   | `prompt.context` blocks        | Nothing                               | Blocks beside the prompt until invalidated |
|  [06]   | `prompt.section`               | Nothing                               | System prompt section                      |
|  [07]   | `prompt.attachment`            | No drawn row                          | Engine reminder, rewritten or dropped      |
|  [08]   | `tool.describe`, `agent.offer` | Nothing                               | Tool descriptions, agent listing           |

- Rewrites of `UserMessage`, `AssistantMessage`, `ToolResult`, and `CommandOutput` rows change the drawing alone, and the model reads the stored row
- `context` on a mod's own `Engine.agent.call` answer is dropped, so a tool body passes it on through `CurrentToolCall.extend`
- `prompt.context` blocks stay until `Engine.ui.invalidate('prompt.context')`, compaction, or `/clear`
- Invalidates ask every hook again, so one runs only when the facts changed

## [04]-[TEXT]

Program text an agent reads (`deny`, `context`, notes, tool results) is report lines:
- Subject line first, then lowercase `label: value` facts, one fact per line, the action that answers it first
- Refusals read subject, reason, values, and the form that works: `WebFetch <url>: refused, person skipped it`
- Teaching notes go once per agent and edits once per call, as each line stays in history and costs tokens on every later request
- Person-only records stay out of model channels: a toast, a placed row, or the debug log
- Faults go to the debug log through `Effect.logWarning`, which the library's logger writes as `$.ui.log` with `{ to: 'debug' }`
