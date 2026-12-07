# [EVENTS_TOOLS_AGENTS]

Hooks, declared tools, and agent types share one `mount` call and one runtime. Template `templates/runner-tool.ts` holds a model-callable tool that starts the mod's own agent type and follows it to its report.

## [01]-[HOOKS]

`hooks` maps an engine event to `(e, next) => Effect` over the mod's services, and `next(e)` runs the plugins beneath and the engine:
- Keys with no hook register no `on()` line, so an unhooked event costs the engine nothing
- `next({ ...e, field })` rewrites what the rest of the chain sees, and an answer without `next` answers for the chain
- `tool.call` and `agent.register` hear the model's and other plugins' calls; calls the mod raised itself pass by, so an `ask` inside a `tool.call` hook never reenters it
- `ui.press`, `ui.input`, and `ui.select` hear every plugin's controls to route or audit them, and a mod's own controls run their element handlers without them
- `classic.PreToolUse` runs mod hooks above the command hooks of settings files, so a mod's `next(e)` reaches them, and a failing command hook draws the engine's red hook line
- `classic.Stop` and `classic.SubagentStop` hooks pass every later stop of a chain once `stop_hook_active`, and a block already made for one agent and text passes on the second try
- `turn.step` takes a `Channel` of the engine's chunks ending in the step's result, the one streaming event, and `next.reply({ answer, toolUses })` answers a step with no model request
- Hook failures log `<event>[:<tool>] hook failed: throw|timeout[: <message>]` to the debug log and pass the event on, and an Escape-interrupted hook settles with the abort reason, logging nothing

## [02]-[MODS]

`mount(on, mod, ...mods)` from `@rasm/claude-harness/mount` takes one or more mods, and `Mod.combine(first, ...rest)` from `@rasm/claude-harness/mod` composes mods before mounting:
- Tables chain in argument order, the first outermost, so each mod's `next(e)` reaches the next mod's hook before the engine
- Layers merge into one runtime, and hooks, `turn.step` streams, tools, and agent types merge across mods
- `render` and `band` belong to the first mod alone, and a later mod declaring either fails to type-check
- `enforce(policy)` from `@rasm/claude-harness/enforcement` is a mod: it judges tool calls and their output by a policy, its refusals and notes in report lines

## [03]-[BUDGETS]

Hooks run under engine budgets and inside one shared worker:
- Each dispatch has 10 s of the hook's own time, and the clock stops while `next(e)` or an engine call is in flight
- Bodies waiting on an Effect timer die at the 10 s budget, `tool.run` included
- Bodies waiting on an engine call (a spawned child, an agent, an ask) run whole
- Synchronous stretches past about 5 s wedge the worker, so long work is an engine call or a forked fiber
- Runtimes build at the session's first hosted event and end at `session.end`, so layers hold no state that must outlive the session
- `/clear` and `--resume` end a runtime while the process stays, and the next event builds a new one
- Module variables start over on every reload of the mod, and state that must survive goes in the plugin store (`KeyValueStore`)

## [04]-[TOOLS]

`tools` declares model-callable tools as `{ input, description, isDeferred, run }` records:
- JSON schemas derive from the `input` Effect `Schema`, and `run(input, e, next)` gets the decoded input and the call (`e.tool_use_id`, `e.agentId`)
- Tools take the name `mcp__<plugin>__<key>` at registration, drawn as `<plugin> - <key> (MCP)`; `Engine.plugin.tools` maps each key to that name for rows and agents that read it
- `isDeferred: false` puts the schema in the prompt's tool list, and absent it waits behind ToolSearch
- Failed runs answer `{ deny: '<key>: <reason>' }` and log `message="tool failed"` with the `tool` key and cause
- Registration runs as the runtime builds, and the hook matches the declared names alone, as an unmatched `tool.run` hook slows every tool

## [05]-[AGENTS]

`agents` declares agent types, each the engine's agent definition less `name` plus `isOffered`:
- Type names read `<plugin>:<key>`, held in `Engine.plugin.agents`
- `isOffered: false` hides the type from the model's agent listing while the mod's own start still runs it
- `Engine.callTool({ tool: 'Agent', input: { subagent_type, description, prompt } })` starts the agent in the background, answering `result.agentId` at once
- Engines tell the calling loop when the agent ends, and an `agent.report` hook reads its `status` and `text`
- Auto mode judges a mod's own tool and `Agent` call like the model's, so a `tool.check` hook allows them, or the call reads `Not run`
- Subagent events reach every hook, the mod's included, so a hook that starts an agent on an event the agent also raises checks `e.agentId`

## [06]-[SERVICES]

Every layer and handler reads the library's services and the platform services built on the engine:
- `Engine` from `@rasm/claude-harness/engine`: `deliver`, `invalidate`, `callTool`, `compile`, `isRunning`, `turns`, and `Engine.Delivery`
- `Engine.cwd`, `root`, and `id` read the session, and `plugin` holds `name`, `root`, `tools`, and `agents`
- `Engine.agents` keys the session's live agents by id, `limits` reads agent bounds, `messages(agent)` a conversation, `repo` the repository
- `Ui` from `@rasm/claude-harness/ui`: `draft`, `panes`, `placed`, `theme`, `ask`, `focus`, `scroll`, and `Ui.Answer`
- `Ledger` from `@rasm/claude-harness/ledger`: `uses`, `track`, `amend`, and `Ledger.Use`
- `FileSystem`, `Path`, `ChildProcessSpawner`, `KeyValueStore`, `ConfigProvider`: Effect's platform services over the engine, with child `pid` and `stdin`
- `Bash` from `@rasm/claude-harness/bash`: `shell(agent)` answers the agent's shell dialect, folder, an anchored `Path`, and `exec(script)`
- `exec` of `Bash.shell` runs one parsed command as the Bash tool's shell would, its handle holding the program's pid, and needs the plugin's `hooks/main.wasm`
