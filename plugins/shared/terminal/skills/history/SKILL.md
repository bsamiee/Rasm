---
name: history
description: "Use before answering what earlier work ran, printed, failed, found, or decided, after a compaction, and before rerunning a slow command or asking the owner something an earlier session settled, covering atuin threads and history"
---

# [TERMINAL_HISTORY]

Threads hold each Claude Code and Codex session (prompts, replies, each tool call with input, output clipped to 64 KiB, and failure), and history holds each owner and agent shell command with exit code and duration.

## [01]-[READS]

MCP calls answer each need, the CLI adds time, folder, and exit bounds, and DuckDB adds counts:

| [INDEX] | [NEED]                                     | [CALL]                                                                       |
| :-----: | :----------------------------------------- | :--------------------------------------------------------------------------- |
|  [01]   | Recent sessions of a project               | `atuin_threads_list` `cwd: "."`, `since: "today"`                            |
|  [02]   | Session naming a topic, file, error        | `atuin_threads_search` `terms`, `include_subagents: true`                    |
|  [03]   | Owner prompts, or messages holding words   | `atuin_threads_read` `roles: ["user"]`, or `query` over output too           |
|  [04]   | Session end, or record with `← error`      | `atuin_threads_read` `start: -10`, or pages from `start: 0`                  |
|  [05]   | Subagent final output                      | `atuin_threads_read` id from page header `children`, `start: -1`, `limit: 1` |
|  [06]   | Failed or owner commands                   | `atuin_history` `only_failed: true`, `authors` `$all-agent` or `$all-user`   |
|  [07]   | Owner command output, never agent output   | `atuin_output` `ranges: [[-80, -1]]`, `atuin_output_search` `terms`          |
|  [08]   | Commands in a time window, folder, or exit | `atuin search` `--after`, `--before`, `--cwd`, `-e <code>`, `--author`       |
|  [09]   | Counts, rates, durations, and token use    | DuckDB `READ_ONLY` attach, `sqlite` extension loads itself                   |

## [02]-[LIMITS]

- `atuin_threads_search` matches text, tool names, and inputs, never output -> search a command word, then `atuin_threads_read` `query`
- `atuin_threads_read` pages show inputs and 400 characters of each successful output against its tool description, `limit: 1` one message whole
- List, search, and page headers cut `children` to 3, `atuin_threads_list` `include_subagents: true` and ndjson `children_atuin_ids` list each
- Calls in a `cwd_filter` folder or matching `history_filter` keep the tool name alone, `command_filter` matches keep input and failure without output
- Ids: harness session id or unique prefix, last 8 digits of an atuin id, `agent-<id>`, or `latest`
- `atuin search` takes `--filter-mode global --search-mode fulltext` over workspace and fuzzy configuration, and `-f '{uuid}'` as `atuin_output` id
- `atuin search --exclude-exit -1` beside `--exclude-exit 0` drops running commands
- CLI and DuckDB runs record themselves, which `rg -v 'atuin search'` and the `parse_filename(getenv('DB'))` filter drop, and MCP calls record nothing

## [03]-[COUNTS]

```bash
DB=${XDG_DATA_HOME:-$HOME/.local/share}/atuin/history.db DAYS=<days> WORD=<word> duckdb <<'SQL'
ATTACH getenv('DB') AS a (READ_ONLY);
FROM a.history
SELECT author, day: to_timestamp(timestamp / 1e9)::DATE, n: count(), failed: count() FILTER (exit <> 0),
    p90_s: round(quantile_cont(duration / 1e9, 0.9), 1)
WHERE deleted_at IS NULL AND exit <> -1 AND timestamp > epoch_ns(now() - to_days(getenv('DAYS')::INTEGER))
    AND contains(command, getenv('WORD')) AND NOT contains(command, parse_filename(getenv('DB')))
GROUP BY ALL ORDER BY day DESC;
SQL
```

- `history` `timestamp` and `duration` count nanoseconds, and a running command holds `exit` and `duration` `-1`
- `author_kind` `2` marks an agent and `NULL` the owner, and `session` names a hook session, never a thread
- `threads.db` `sessions` holds `harness` (`1` Claude Code, `2` Codex), `parent_kind` `0` for a subagent, `cwd`, `model`, and `last_reply`
- `sessions` `usage_*` columns hold tokens beside millisecond `started_at`, and messages stay compressed behind `atuin threads show`

## [04]-[TIMELINE]

`atuin_threads_read` shows no durations. One line per prompt, reply, and call, with duration and error text on failure alone:

```bash
atuin threads show <id> --style ndjson | jq -rn --argjson w 200 '
  def secs: (.[:19] + "Z" | fromdateiso8601) + ((.[20:23] | tonumber? // 0) / 1000);
  def line: tostring | gsub("\\s+"; " ") | .[:$w];
  [inputs | select(.kind == "message")] as $ms
  | INDEX($ms[] | .timestamp as $t | .content[]? | select(.type == "tool_result") | {id: .tool_use_id, $t, e: .is_error, c: .content}; .id) as $res
  | $ms[] | .timestamp as $t | .role as $r | .content[]?
  | (select(.type == "text" and ($r | IN("user", "assistant"))) | "\($t[11:19]) \($r): \(.text | line)"),
    (select(.type == "tool_call") | $res[.id] as $x | add(
      "\($t[11:19]) → \(.name) \(.input | fromjson? // . | line)",
      ($x | values | " \(((.t | secs) - ($t | secs)) * 10 | round / 10)s"),
      ($x | select(.e) | " ✗ \(.c | line)")))'
```

`atuin resume <id> --print` prints the folder change and resume command, `--fork` continues a copy, and `--in <harness>` writes the thread into another harness.
