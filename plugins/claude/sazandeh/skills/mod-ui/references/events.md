# [EVENTS_TOOLS_AGENTS]

Hooks, tools, commands, and agent types of one mod share one runtime. Template `templates/agent-tool.ts` holds a tool and a command that start the mod's own agent type and follow it to its report.

## [01]-[HOOKS]

`registerMod(on, options, mod)` registers what the `Mod` value declares, and `on(...)` adds each further hook with the engine's own types, `e` narrowed by its matcher:

```ts
on('tool.call', { tool: 'WebFetch' }, ($, e, next) => runHook($, mod, next, (proceed) => proceed({ ...e, url: e.url.replace('http:', 'https:') })));
hookTurnStep(on, { agentId: /./v }, mod, (e, { reply }) => Effect.succeed(e.index === 0 ? Option.none() : Option.some(reply({ answer: 'done' }))));
```

- `runHook` from `@rasm/claude-mods/hooks/run` runs an Effect over the mod's services, and an interrupted hook settles as the engine's abort
- `hookTurnStep` from `@rasm/claude-mods/hooks/turn-step` hooks the model steps of a turn with a `Channel` of chunks ending in the step's result
  - The body answers an `Option`: `None` leaves the step to the engine, and `Some` holds the channel that stands for it
  - `proceed(e)` asks the model, and `reply({ answer, toolUses })` answers the step with no request
- `streamHook` from `@rasm/claude-mods/hooks/stream` runs any other streamed event inside its `async function*` hook
- `recordToolCalls(on, mod)` from `@rasm/claude-mods/hooks/record-tool-calls` keeps the `ToolCalls` of a mod's layer up to date, less the mod's own calls
- `Engine.session.claimStop(e, reason)` is true once per reason in `classic.Stop` and `classic.SubagentStop` hooks, and false while a block runs
- `classic.*` hooks of a mod run above the command hooks of settings files, so `proceed(e)` reaches those

[VALIDATOR]:
- Event names are string literals at each `on(...)`: a loop or a table over names keeps the module from loading
- `$` passes as the direct argument of a function bound in the module itself, an arrow included, or of an imported function declaration
- `$` reaches no imported arrow, object, alias, method, or callback, as the library's own build chunk counts as an import
- `on` passes to any function that returns nothing, imported arrows included, and an `on(...)` value takes `.catch` alone
- Hooks are inline functions or ones bound at module level, and a `turn.step` hook is an inline `async function*`
- One hook per event goes without a matcher, and a second one takes a matcher
- `registerMod` registers its own hooks under matchers, so every event still has its unmatched hook for the mod

[FAILURES]:
- Failed hooks log `message="hook failed"` with the `event` and are skipped: the plugins beneath and the engine run in their place
- Guards answer for their own failure, as `templates/ask.ts` does:
  - `on(...).catch((_, e, proceed) => (proceed.called ? proceed(e) : { deny: '<reason>' }))`
- Hooks hear calls of their own mod too, `next.origin.plugin` naming the caller, and the engine skips a hook its own call reaches again
- Subagent events reach every hook, so a hook meant for the main loop checks `e.agentId === undefined`
- `ui.press`, `ui.input`, and `ui.select` hooks hear the mod's own controls, and with `{ plugin: '*' }` in the matcher those of every plugin

## [02]-[BUDGETS]

Every hook has a budget of its own time per dispatch, which `next.budget` states (`ms`, `remainingMs`): 10 s, or 40 s in a build with no JIT:
- Time inside `proceed(e)` and engine calls (a child process, an agent, an ask) leaves the clock standing
- Effect timers alone (`Effect.sleep`, `Schedule`) run the clock, so a hook that polls ends at the budget
- `Effect.timeout` around an engine call costs nothing while that call is in flight
- `ui.render` hooks hold engine calls for 30 s in all, and `tool.call`, `tool.check`, and `tool.run` for 20 minutes
- Asks, tool calls, agents, and the body of the mod's own tool stand outside the 20 minutes
- Work that outlives its hook goes to `Engine.session.waitUntil(effect, { label })`, which holds the session open until it ends and prints a failure
- Synchronous stretches of seconds block every plugin's hooks, as one worker runs them all
- `/clear` and `--resume` keep the runtime and its layers, so a service holding session facts resets them with `Engine.session.onEnd` in its `make`
  - `onEnd(({ sessionId, reason }) => effect)` runs before every end of the session, `/clear` and `--resume` included
  - `onCompact((trigger) => effect)` runs after each compaction of the main conversation, never after one skipped, precomputed, or of an agent
- Module variables start over on every reload of the mod, and state that must survive goes in `Store`

## [03]-[TOOLS]

`toolkit` takes an Effect `Toolkit`, its handlers bound by `toolkit.toLayer` in the mod's `layer`:

```ts
const toolkit = Toolkit.make(
    Tool.make('count_lines', { description: 'Counts the lines of a file', parameters: Schema.Struct({ path: Schema.String }), success: Schema.Int, failure: Schema.String, dependencies: [FileSystem.FileSystem] })
        .annotate(Tool.Readonly, true)
        .annotate(Tool.DeferLoading, false),
);
const layer = toolkit.toLayer({
    count_lines: ({ path }) => FileSystem.FileSystem.use((fs) => fs.readFileString(path)).pipe(Effect.mapBoth({ onSuccess: (text) => text.split('\n').length, onFailure: ({ message }) => message })),
});
```

- Tools take the name `mcp__<plugin>__<key>` at registration, drawn as `<plugin> - <key> (MCP)`, and `Engine.plugin.tools` maps each key to it
- `parameters` is the schema the model reads, and arguments outside it deny the call before the handler runs
- `failure: Schema.String` is the text of the refusal the model reads, and any other failure denies with its message and logs `message="tool failed"`
- `Tool.DeferLoading` `false` puts the schema in the prompt's tool list, and without it the tool waits behind ToolSearch
- `Tool.Readonly`, `Tool.Destructive`, and `Tool.Title` reach the engine's permission and drawing, and `Tool.Meta` holds any other field of its spec
- `CurrentToolCall` from `@rasm/claude-mods/session/current-tool-call`, listed in `dependencies`, holds the call's `tool_use_id` and `agentId`
- `CurrentToolCall.extend({ context, isEnd })` adds text after the result, and `isEnd` ends the turn on it
- Auto mode judges a mod's own tool like any other, so a `tool.check` hook answers `{ decision: 'allow' }` for it, or the call reads `Not run`

## [04]-[COMMANDS]

`commands` declares slash commands, each the engine's spec less `name`, plus the `run` that answers it:

```ts
const commands = { survey: { description: 'Answer a question in the background', run: ({ args }) => Effect.map(survey(args), (agent) => ({ text: `started agent ${agent}`, isTextDisplayOnly: true })) } };
```

- `aliases` run the same effect, `e.command` holding the declared name and `e.args` the rest as typed
- Failures of `run` print as `/<command> failed: <message>`, and a command without `run` waits for a `command.run` hook
- `isTextDisplayOnly: true` keeps the text from the model, and `context` beside it is what the model reads
- Commands work headless (`claude -p '/<command>'`) with no model request, which drives a mod from a script

## [05]-[AGENTS]

`agents` declares agent types, each the engine's agent definition less `name`, plus `isOffered`:
- Type names read `<plugin>:<key>`, held in `Engine.plugin.agents`
- `isOffered: false` hides the type from the model's agent listing while the mod's own start still runs it

| [INDEX] | [CALL]                                                                 | [ANSWERS]                      | [CALLING_LOOP] |
| :-----: | :--------------------------------------------------------------------- | :----------------------------- | :------------- |
|  [01]   | `Engine.agent.launch({ subagent_type, description, prompt, agentId })` | Agent id, once it runs         | Hears its end  |
|  [02]   | `Engine.agent.run({ subagentType, description, prompt })`              | `answer` and `reason`, at end  | Hears nothing  |
|  [03]   | `Engine.agent.spawn({ subagentType, description, prompt })`            | `agentId` and `model`, at once | Hears nothing  |

- `Engine.agent.launch` takes the key of a declared type, and `agentId` names the loop that hears the end
- `agent.report` hooks read `status` and `text` of an ended agent, and `{ consumed }` keeps the report from its loop
- `tool.check` allows the mod's own `Agent` call by `next.origin.plugin`, as `templates/agent-tool.ts` does

## [06]-[SERVICES]

Every layer and hook reads the library's services and Effect's platform services over the engine:

| [INDEX] | [SERVICE]             | [HOLDS]                                                                                         |
| :-----: | :-------------------- | :---------------------------------------------------------------------------------------------- |
|  [01]   | `Engine`              | Every `$.noun.method(args)` as `engine.noun.method(args)`, an Effect, and what the library adds |
|  [02]   | `Ui`                  | `ask`, `band`, `openPane`, `place`, `placedRows`, `theme`, `paintDraft`, `Ui.raster`                |
|  [03]   | `Store`               | `get`, `set`, `update`, `lock`: values by schema, kept across sessions                          |
|  [04]   | `FileSystem`, `Path`  | Files of the session's machine                                                                  |
|  [05]   | `ChildProcessSpawner` | Children with `pid`, `stdin`, and streamed output                                               |
|  [06]   | `HttpClient`          | Requests through the engine                                                                     |
|  [07]   | `ConfigProvider`      | Variables the engine gives a hook, then the plugin's options                                    |

Services a mod adds to its `layer`, each from `@rasm/claude-mods/session/<file>`:
- `ToolCalls.layer` (`tool-calls`) records tool calls once `recordToolCalls(on, mod)` runs in `register`
  - `records` holds each call's tool, agent, Bash command, `outcome`, times, commit, and file changes
  - `outcome` is `running`, `refused`, `failed`, or `ended`, and `opaque` marks a call whose changes nothing states
  - Bash calls moved to the background keep `end` empty and hold `background` (`task`, `byUser`) until their notice arrives
- `Bash.layer()` (`bash`) runs commands in the agent's shell
  - Pass `Bash.layer({ programs })` to describe flags and subcommands for additional programs
  - `shell(agentId)` selects the working directory. Each `parse` reads the current session's startup file list and reuses the dialect while the files stay unchanged
  - `command` and `exec` use the working directory and startup files selected for that script. The shell reads their contents at launch
  - `command(script)` inserts `exec` before the program and returns `{ script, command }`. Use `exec(script)` to start it
  - With `ToolCalls.layer`, the record lists the programs and file changes from the original Bash command
  - The library's Vite plugin copies the parser to `hooks/main.wasm`
- `DetachedProcesses.layer` (`detached-processes`) runs programs that survive a reload
  - `start` reserves a session key. Use `list` or `find` to discover a running program and `claim` to take ownership after a reload
  - `wait` returns `Some({ code, end })` or `None` when the exit status is lost. `kill` sends a signal
  - `stop` ends the program and its workers. `release` waits for them to exit on their own. Both remove the output files
  - Session end cancels pending launches and stops owned programs. `stopSession` can select programs by key
  - `reconcile` finishes pending cleanup and stops orphaned programs
- `EngineLanguageModel.layer(options)` (`engine-language-model`) is Effect's `LanguageModel` over the session: a named `model`, or a fork of the conversation
