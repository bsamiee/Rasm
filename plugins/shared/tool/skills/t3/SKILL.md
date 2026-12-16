---
name: t3
description: "Use when running or following T3 Code threads across hosts, accounts, or sessions from outside T3, covering placement, account selection, launches, and follow-ups"
---

# [TOOL_T3]

`t3 thread` drives the running T3 Code server on its host without OAuth or sign-in by issuing and revoking a short-lived local session per call. Running `t3 thread` locally or over `ssh <host>` reaches every host from outside T3. Agents inside T3 call injected MCP tools (`delegate_task`, `t3_thread_launch`, `t3_thread_wait`, `t3_thread_send`), as sandboxed threads can have a read-only `HOME` where the CLI fails.

[SCRIPTS]:
- [01]-[PICK](pick.jq): Ranks ready subscription instances for one usage pool by soonest weekly reset

## [01]-[PLACEMENT]

Host choice follows where files sit and whether work outlives the calling session:

| [INDEX] | [HOST]  | [USE_FOR]                                                            | [SERVER]                                      |
| :-----: | :------ | :------------------------------------------------------------------- | :-------------------------------------------- |
|  [01]   | `derby` | Default for work outliving session, Mac sleep, or heavy builds       | Always-on user service                        |
|  [02]   | `lucky` | Portable Linux work, or overflow when `derby` is busy or unreachable | Always-on user service                        |
|  [03]   | Mac     | Mac apps, paired iPhone, Xcode and Metal, or Mac-only files          | Always-on user service                        |

- `t3 environment list` on any host prints linked hosts and whether each answers
- Remote threads start from published git refs, and `t3 thread start` exposes no `--runtime-mode` or read-only flag
- Use `delegate:codex` for uncommitted local edits, read-only reviews, and `codex exec review`
- Use `delegate:antigravity` for local multimodal reads, swarms, and `/goal` runs

## [02]-[ACCOUNTS]

`pick.jq` reads T3's cache files on `<host>` without touching logins or refreshing tokens and keeps ready subscription instances with at least `room` percent left in every matching window. Default `room` is `10`; pass `10` for short tasks and `30` for long ones, as threads keep their starting account.

```bash
ssh <host> 'cat ~/.t3/caches/*.json' | jq -rs --arg pool <pool> --argjson room <percent> -f pick.jq
```

Pools map each model family to its driver and metered windows:

| [INDEX] | [POOL]          | [DRIVER]      | [WINDOWS]                                   | [MODELS]                                |
| :-----: | :-------------- | :------------ | :------------------------------------------ | :-------------------------------------- |
|  [01]   | `claude`        | `claudeAgent` | `five_hour`, `seven_day`                    | Claude Opus, Sonnet, Haiku              |
|  [02]   | `fable`         | `claudeAgent` | `five_hour`, `seven_day`, `seven_day_fable` | Claude Fable                            |
|  [03]   | `codex`         | `codex`       | `primary`, `secondary`                      | OpenAI Codex models                     |
|  [04]   | `gemini`        | `antigravity` | `gemini-*`                                  | Antigravity Gemini models               |
|  [05]   | `google-claude` | `antigravity` | `3p-*`                                      | Claude and GPT models under Antigravity |

- Output: tab-separated `instance`, `left`, `resets`, and `checkedAt` sorted by soonest weekly reset with unstarted windows last
- ID: pipe to `head -1 | cut -f1` for the `--provider` value
- Host: read caches on `<host>` itself, as each host keeps its own 5-minute refresh and Mac Antigravity caches can report one account
- Fallback: empty `claude` output falls back to `google-claude` when Antigravity fits, or to an API-credit instance

Live instances (API credit and Colab included), model slugs, and option descriptors sit in `<host>`'s caches:

```bash
ssh <host> 'jq -r "objects | select(.enabled and .status == \"ready\") | [.instanceId, .driver, .displayName, ([.models[]?.slug] | join(\",\"))] | @tsv" ~/.t3/caches/*.json'
ssh <host> 'jq -c ".models[] | {slug, options: [.capabilities.optionDescriptors[]? | {id, values: [.options[]?.id]}]}" ~/.t3/caches/<instance>.json'
```

- Selection: `--provider <instance>` and `--model <slug>` pair together; omitting both uses project defaults and T3's fallback
- Options: `--option <id>=<value>` repeats per option (`true` and `false` parse as booleans) and requires `--provider` and `--model`
- Examples: Codex `reasoningEffort=xhigh` and `serviceTier=default`, Claude `effort=high` and `fastMode=true`, Antigravity `thought_level=high`

## [03]-[START]

Projects take a project ID or any path inside the project or its linked git worktrees. Quote `~` paths for remote `$HOME` expansion:

```bash
ssh -T <host> "t3 thread start '~/Developer/<project>' - --worktree <base-ref> --generate-title --provider <instance> --model <slug> --option <id>=<value> --wait --json" < <brief> > <result.json>
```

- Wait: run `--wait` as a calling-agent background shell command; `mcp__delegate__run` stops idle SSH clients after 20 minutes
- Worktree: pass `--worktree <branch|tag|commit>` (commonly `origin/main`) for writes and `--branch <name>` to name its branch
- Root checkout: omitting `--worktree` edits the project folder on `<host>` in place
- Brief: `-` reads stdin over SSH to keep briefs local; tool-sent messages include an automated-sender tag, requiring explicit authority to act
- Schema: `--output-schema <remote-path>` reads a JSON Schema on `<host>` and returns matching data in `.output`
- Polling: `--wait` polls on `<host>` in 15-second slices and follows restarts and background wakes, using one `auth_sessions` entry
- Loops: repeated `show` or `list` calls each insert an unpruned `auth_sessions` row
- Mode: `start` inherits project `runtimeMode` (`full-access` on servers); check `runtimeMode` in `show --json` or `list --json` when it matters
- Dropped links: omit `--wait` to return `{threadId, projectId, runId}` at once; dropped SSH waits leave threads running and sessions unrevoked

## [04]-[FOLLOW_UP]

With `--json`, stdout receives JSON before the exit code even on failure or pause, and errors print as one line on stderr:

| [INDEX] | [EXIT] | [MEANING]                                                                         |
| :-----: | :----- | :-------------------------------------------------------------------------------- |
|  [01]   | `0`    | Command or waited run completed                                                   |
|  [02]   | `2`    | Waited run paused on pending question (`status: "waiting"`)                       |
|  [03]   | `1`    | Failed, cancelled, interrupted, rolled back, unreachable server, or invalid usage |

```bash
ssh -T <host> "t3 thread send <threadId> - --wait --json" < <message> > <result.json>
ssh <host> "t3 thread list --project '~/Developer/<project>' --json"
ssh <host> "t3 thread show <threadId> --json"
ssh <host> "t3 thread configure <threadId> --provider <instance> --model <slug> --option <id>=<value> --json"
```

JSON shapes returned per subcommand:

| [INDEX] | [SUBCOMMAND]         | [JSON_OUTPUT]                                                                                             |
| :-----: | :------------------- | :-------------------------------------------------------------------------------------------------------- |
|  [01]   | `start`, `send` wait | `{threadId, runId, status, reply, error, output?}`                                                        |
|  [02]   | `start`              | `{threadId, projectId, runId}`                                                                            |
|  [03]   | `send`               | `{threadId, messageId, runId, status, delivery, link?, taskId?}` (or `requestId`, `delivery: "answered"`) |
|  [04]   | `show`               | `{thread, messages: [{role, runId, text}], error}` (`--messages <n>`, default `10`)                       |
|  [05]   | `list`               | Project threads newest first (excluding subagents) with `link`, `runtimeMode`, `waitingForInput`          |
|  [06]   | `configure`          | `{instanceId, model, options?}`                                                                           |

- Questions: `send` answers a single open question in place of queuing a turn; 2 or more waiting questions exit `1` for owner response in T3
- Guard: check `.thread.pendingRequestCount == 0` in `show --json` before sending a status note or new turn to an active thread
- Recovery: dropped waits leave threads running on `<host>`; find `threadId` with `list --json` and inspect state and error with `show --json`
- Model changes: `configure` sets the next turn's model, while a running turn keeps its model and blocks a provider change
