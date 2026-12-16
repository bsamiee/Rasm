---
name: t3
description: "Use when starting, following, reading, or continuing T3 Code threads across machines, covering account choice, worktrees, questions, and handoff"
---

# [TOOL_T3]

Claude Code, Codex and Antigravity outside T3 run `t3 thread` on the machine hosting the thread. Keep the host, project, thread ID and run ID together across sessions. Choose the account once at launch. A quota pause stays on that account.

[SCRIPTS]
- [01]-[ACCOUNTS](scripts/accounts.jq) shows configured instances and their last usage readings, excluding caches left by removed accounts

## [01]-[PLACEMENT]

- For an existing thread, use its original host from any machine. For a new thread, choose the host with the checkout, tools and devices the job needs. An always-on server keeps working while the laptop sleeps.
- `t3 environment list --json` shows peers of the local service, their access and reachability. The CLI addresses only the local service. Run the command inside each SSH example directly when already on that host.
- `t3 thread start` inherits the project's runtime mode and has no read-only switch. Use a local read-only delegate when the task requires enforced read-only access.
- Inside a T3 thread, use the injected tools in [05]. The CLI needs a writable T3 home to open and revoke a local session.
- The desktop refuses a pairing link for a machine it already saves ("That address claims to be <host>, which is already saved"), so `t3-pair` cannot add a backend for it.
- Give a saved machine a new route from its row under Settings → Environments → Routes → Add route, with the address and code that `t3 auth pairing create --json --base-url <address>` prints on that host.

## [02]-[ACCOUNT]

Run from this skill's folder. The first command sends the jq program to the host. Pick one instance there, then read that instance's model slugs and option values.

```bash
ssh -T <host> 'cd ~/.t3 && jq -nc "$(cat)" userdata/settings.json caches/*.json' < scripts/accounts.jq
ssh -T <host> 'jq -c ".models[] | {slug, options: [.capabilities.optionDescriptors[]? | {id, values: [.options[]?.id]}]}" ~/.t3/caches/<instance>.json'
```

- On this machine use `jq -nc -f scripts/accounts.jq ~/.t3/userdata/settings.json ~/.t3/caches/*.json`.
- Honor the owner's choice. Otherwise choose a ready instance with room for the job. A missing reading or a reset since `usageAt` leaves current capacity unknown. API credit and Colab compute are separate payers.
- Codex windows can be weekly alone. Claude Fable has a separate weekly window alongside shared limits. Antigravity meters Gemini under `gemini-` and Claude and GPT under `3p-`.
- Pass the instance ID and slug together. Repeat `--option <id>=<value>` for model options. Boolean flags take `true` or `false`. A thread's settings are readable with `t3 thread configure <threadId> --json`.

## [03]-[START]

```bash
ssh -T <host> "t3 thread start '~/Developer/<project>' - --title '<title>' --provider <instance> --model <slug> --worktree <base-ref> --wait --json" < <brief>
```

- `-` reads the local brief over SSH. Give the task a distinctive title so a lost reply is recoverable by project. Put the authority to act in the brief because T3 marks automated senders.
- The project takes an ID or a path on the host. Even a path inside a worktree resolves to its project. Omit `--worktree` to use the primary checkout in place. That is the CLI default even when the app opens worktrees.
- For a requested worktree, choose a ref present on the host. `origin/main` carries published work alone. Add `--branch <name>` to name the branch. For an existing worktree use [05].
- `--output-schema <path>` reads a JSON Schema on the host and returns structured output in `.output`.
- Run `--wait` in a background terminal and wait on that job. It follows restarts and background wakes. An idle SSH client can outlast a delegate runner's timeout.
- For immediate IDs, omit `--wait`. Save `threadId`, `projectId` and `runId` from stdout. The CLI attaches a wait only to `start` and `send`.

## [04]-[FOLLOW_UP]

```bash
ssh -T <host> "t3 thread list --project '~/Developer/<project>' --json"
ssh -T <host> 't3 thread show <threadId> --messages <count> --json'
ssh -T <host> 't3 thread send <threadId> - --wait --json' < <message>
```

- A lost wait leaves the run on its host. Recover its ID from the newest matching project row and open its `link` for live progress. Each CLI read creates a session row, so use [05] for a continuous wait.
- Read `.thread`, `.messages[]` and `.error`. Match replies by `runId` when another session has sent a turn. `--messages 0` reads status alone.
- Before sending, inspect `.thread.pendingRequestCount`. With one pending question, `send` answers it. Send only the intended answer. Multiple questions need individual answers in T3.
- A waited run prints `threadId`, `runId`, `status`, `reply` and `error`. Exit `0` with `completed` carries the reply. Exit `2` with `waiting` needs input. On exit `1` read the run error or stderr. A launch failure or broken transport can leave stdout empty. Recover by title before retrying.

## [05]-[LINKED_ENVIRONMENTS]

Inside T3 or through an existing T3 MCP connection, use `t3_environment_links` and carry the chosen `environmentId` through project and thread calls. Outside agents with shell access need no MCP sign-in for [01] through [04].

1. Find the destination's `projectId` with `t3_project_list`. Use `orchestrator_capabilities` with `search` for a model on that host.
2. Call `t3_thread_launch` with `projectId`, `title`, `message`, `modelSelection` (`instanceId` and `model`) and a stable `clientRequestId`. Reuse that request ID on a lost reply. To bind an existing checkout set `workspaceStrategy` to `{"type":"existing_worktree","worktreePath":"<absolute-path>"}`.
3. For several repositories use the folder project with `workspaceStrategy.type` set to `worktree` and `repositories` set to the selected `[{"path":"<tracked-path>"}]`. Its sibling checkouts share a branch name. Each repository with a flake runs its own setup.
4. Pass `threadId` and `runId` to `t3_thread_wait`. On timeout follow `next` when present, otherwise wait again. Read with `t3_thread_read` and continue with `t3_thread_send`. Inside T3 use `delegate_task` with `target.environmentId` for a child task.
5. Use the thread's **Servers** list to open its dev server on the remote host. The first streamed tab downloads Chromium there. Only agents inside the thread can drive its `preview_*` tools.

## [06]-[ACTIONS]

Every project inherits its actions from `defaultProjectScripts` in its host's settings, which the machine configuration declares for every host. No repository holds a `t3.json`: its `scripts` only fill an import menu on one host, and a folder project ignores the files of its tracked repositories.

To give one project its own action, read the resolved `scripts` from `t3_project_read`, add an entry with a unique `id`, an `icon` and `runOnWorktreeCreate`, and send the complete list to `t3_project_update` with that host's `environmentId` and `projectId`. This replaces the project's list and ends inheritance, so keep the inherited setup in it. Only the first setup action runs.

## [07]-[MOVE]

To move execution, choose **Continue on another machine** on an idle Git thread. An agent inside that thread calls `t3_thread_handoff` last with the destination `environmentId` and remaining work in `continuationPrompt`. End the turn for owner confirmation. Another message before the move cancels it.

The destination needs the chosen provider and repository. T3 carries unpushed commits and local edits into a new worktree. Ignored files stay behind. A bundle above 50 MB requires a push first. Plain folder projects cannot move. Follow the read-only source's link to the new thread and recreate any required schedules there.
