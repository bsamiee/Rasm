---
name: history
description: "Use before answering what earlier shell work ran, printed, or failed, after a compaction, and before rerunning a slow command, covering atuin shell history and output"
---

# [TERMINAL_HISTORY]

History holds each owner and agent shell command with exit code, working directory, and duration, and output capture stores owner terminal output by command id.

## [01]-[READS]

MCP calls answer each need, the CLI adds time, folder, and exit bounds, and DuckDB adds counts:

| [INDEX] | [NEED]                                     | [CALL]                                                                     |
| :-----: | :----------------------------------------- | :------------------------------------------------------------------------- |
|  [01]   | Failed or owner commands                   | `atuin_history` `only_failed: true`, `authors` `$all-agent` or `$all-user` |
|  [02]   | Owner command output, never agent output   | `atuin_output` `ranges: [[-80, -1]]`, `atuin_output_search` `terms`        |
|  [03]   | Commands in a time window, folder, or exit | `atuin search` `--after`, `--before`, `--cwd`, `-e <code>`, `--author`     |
|  [04]   | Counts, rates, and durations               | DuckDB `READ_ONLY` attach on `history.db`, `sqlite` loads itself           |

## [02]-[LIMITS]

- To scope `atuin_threads_list` or `atuin_threads_search` to a checkout, pass its absolute path as `cwd`. The shared server resolves `.` from its own working directory.
- `atuin_output` and `atuin_output_search` capture owner shell output only, never agent subshells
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
- `author_kind` `2` marks an agent and `NULL` the owner, and `session` names the shell session
