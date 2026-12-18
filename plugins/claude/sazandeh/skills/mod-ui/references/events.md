# [EVENTS_TOOLS_AGENTS]

Hooks, declared tools, and agent types share one `mount` call and one runtime. Template `templates/runner-tool.ts` holds a model-callable tool that starts the mod's own agent type and follows it to its report.

## [01]-[HOOKS]

`hooks` maps an engine event to `(e, next) => Effect` over the mod's services, and `next(e)` runs the plugins beneath and the engine:
- Keys with no hook register no `on()` line, so an unhooked event costs the engine nothing
- `next({ ...e, field })` rewrites what the rest of the chain sees, and an answer without `next` answers for the chain
- `tool.call` and `agent.register` hear the model's and other plugins' calls
- Calls the mod raised itself pass by, so an `ask` inside a `tool.call` hook never reenters it
- `ui.press`, `ui.input`, and `ui.select` route or audit every plugin's controls, and a mod's own controls run their element handlers without them
- `classic.Stop`, `classic.SubagentStop`, `classic.Notification`, `classic.StopFailure`, and `classic.PostCompact` run mod hooks above the command hooks of settings files, so a mod's `next(e)` reaches them
- Failing command hooks draw the engine's red hook line
- `classic.Stop` and `classic.SubagentStop` hooks pass every later stop of a chain once `stop_hook_active`
- Blocks already made for one agent and text pass on the second try
- `turn.step`, the one streaming event, takes a `Channel` of the engine's chunks ending in the step's result
- `next.reply({ answer, toolUses })` answers a step with no model request
- Hook failures log `<event>[:<tool>] hook failed: throw|timeout[: <message>]` to the debug log and pass the event on
- Escape-interrupted hooks settle with the abort reason and log `hook aborted` in place of `hook failed`

## [02]-[MODS]

`mount(on, mod, ...mods)` from `@rasm/claude-harness/mount` takes one or more mods:
- Tables chain in argument order, the first outermost, so each mod's `next(e)` reaches the next mod's hook before the engine
- Layers merge into one runtime, and hooks, `turn.step` streams, tools, and agent types merge across mods
- `render` and `band` belong to the first mod alone, and a later mod declaring either fails to type-check

## [03]-[BUDGETS]

Hooks run under engine budgets and inside one shared worker:
- Each dispatch has 10 s of the hook's own time, and the clock stops while `next(e)` or an engine call is in flight
- Bodies waiting on an Effect timer die at the 10 s budget, `tool.run` included
- Bodies waiting on an engine call (a spawned child, an agent, an ask) run whole
- Synchronous stretches past about 5 s wedge the worker, so long work is an engine call or a forked fiber
- Runtimes build at the session's first hosted event and end at `session.end`, so layers hold no state that must outlive the session
- `/clear` and `--resume` keep the runtime and its layers, emptying the running-turn set and stop blocks alone, so a layer resets its own session state in a `session.end` hook on `reason` `clear` or `resume`
- Module variables start over on every reload of the mod, and state that must survive goes in the plugin store (`KeyValueStore`)

## [04]-[TOOLS]

`tools` declares model-callable tools as `{ input, description, isDeferred, run }` records:
- JSON schemas derive from the `input` Effect `Schema`, and `run(input, e, next)` gets the decoded input and the call (`e.tool_use_id`, `e.agentId`)
- Tools take the name `mcp__<plugin>__<key>` at registration, drawn as `<plugin> - <key> (MCP)`
- `Engine.plugin.tools` maps each key to that name for rows and agents that read it
- `isDeferred: false` puts the schema in the prompt's tool list, and absent it waits behind ToolSearch
- Failed runs answer `{ deny: '<key>: <reason>' }` and log `message="tool failed"` with the `tool` key and cause
- Registration runs as the runtime builds, and the hook matches the declared names alone, as an unmatched `tool.run` hook slows every tool

## [05]-[AGENTS]

`agents` declares agent types, each the engine's agent definition less `name` plus `isOffered`:
- Type names read `<plugin>:<key>`, held in `Engine.plugin.agents`
- `isOffered: false` hides the type from the model's agent listing while the mod's own start still runs it
- `Engine.callTool({ tool: 'Agent', input: { subagent_type, description, prompt } })` starts a background agent, answering `result.agentId` at once
- Engines tell the calling loop when the agent ends, and an `agent.report` hook reads its `status` and `text`
- Auto mode judges a mod's own tool and `Agent` call like the model's, so a `tool.check` hook allows them, or the call reads `Not run`
- Subagent events reach every hook, the mod's included, so a hook that starts an agent on an event the agent also raises checks `e.agentId`

## [06]-[SERVICES]

Every layer and handler reads the library's services and the platform services built on the engine:
- `Engine` from `@rasm/claude-harness/session/engine`: `deliver`, `invalidate`, `callTool`, `compile`, `isRunning`, `turns`, and `Engine.Delivery`
- `Engine.cwd`, `root`, and `id` read the session, and `plugin` holds `name`, `root`, `tools`, and `agents`
- `Engine.agents` keys the session's live agents by id, `limits` reads agent bounds, `messages(agent)` a conversation, `repo` the repository
- `Ui` from `@rasm/claude-harness/session/ui`: `draft`, `panes`, `placed`, `theme`, `ask`, `focus`, `scroll`, `Ui.Answer`, and `Ui.paint`
- Provide `Ledger` from `@rasm/claude-harness/session/ledger` with `Layer.effect(Ledger, Ledger.make)`
- `ledger.track(e, next(e))` records each call in `ledger.uses`
  - Call's tool, agent, Bash command, times, commit, and file changes
  - Programs a Bash command ran, when the mod's layer holds `Bash`
  - A Bash call moved to the background keeps `end` empty and holds `background` (`task`, `byUser`)
- `ledger.settle(e)` in a `prompt.submit` hook ends a backgrounded call when its task notification arrives
- `FileSystem`, `Path`, `ChildProcessSpawner`, `KeyValueStore`, `ConfigProvider`: Effect platform services over the engine with child `pid`, `stdin`
- Provide `Bash` from `@rasm/claude-harness/session/bash` with `Layer.effect(Bash, Bash.make())`
- `bash.shell(agent)` offers `read` and `exec` using the agent's shell, environment, and working directory, and each child handle holds its pid
- `exec` needs the plugin's `hooks/main.wasm`
