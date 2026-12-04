---
name: notebooklm
description: Install, authenticate, troubleshoot, and operate Gemini Notebook through the notebooklm-py CLI or typed async Python API. Use for notebook and source management, grounded chat and research, and artifact generation or download when the user mentions Gemini Notebook, notebooklm-py, the notebooklm CLI, or its Python API. Do not use for the generic Gemini API or unrelated content creation.
---
<!-- notebooklm-py v0.8.6 -->
# [SEARCH_NOTEBOOKLM]

Use the `notebooklm` CLI for agent workflows. Prefer `--json` and explicit IDs so every operation is inspectable and safe under concurrency. Use the typed async Python API only when the user requests application code or the CLI cannot express the workflow. The readiness, identity, authorization, and credential-handling rules below apply to both interfaces.

## [01]-[SETUP_AND_AUTHENTICATION]

Requires Python 3.10+. A host without the `notebooklm` command installs it with uv, application code adds the package to its project environment (`uv add "notebooklm-py[browser]"`):

```bash
uv tool install "notebooklm-py[browser,cookies,headless]"
```

For unattended or headless work, prefer durable profile-backed master-token auth over a copied cookie snapshot. Extra `headless` holds it; the one-time automatic OAuth capture also needs `[browser]`. On a trusted workstation run `notebooklm login --master-token --account <email>`, then deploy `master_token.json`, not `storage_state.json`, to the selected profile. `NOTEBOOKLM_HOME` selects the private base directory and `NOTEBOOKLM_PROFILE` selects its profile; defaults resolve to `~/.notebooklm/profiles/default/master_token.json`.

In CI, `NOTEBOOKLM_MASTER_TOKEN_JSON` is a secret-transport convention, not an environment variable the package reads directly. Write its exact value to the selected profile's `master_token.json` with mode `0600`, unset it, then run `notebooklm auth refresh` to mint `storage_state.json`. A sibling master token can automatically re-mint expired file-backed cookies. Inline `NOTEBOOKLM_AUTH_JSON` is only a short-lived fallback; it bypasses this recovery path.

Use PyPI or a release tag, not an unreleased `main` checkout. When available, consult the [installation guide](https://github.com/teng-lin/notebooklm-py/blob/main/docs/installation.md).

Before a workflow, verify real authentication rather than merely parsing the cookie file:

```bash
notebooklm auth check --test --json
```

Require `.status == "ok"` and `.checks.token_fetch == true`. If validation fails:
- With a display, run `notebooklm login` and validate again
- Headless machines install `[cookies]` and run `login --browser-cookies <browser>`, after `auth inspect --browser <browser>` for an unclear account
- Stale cookies take `notebooklm auth refresh`, or `notebooklm auth refresh --browser-cookies <browser>` after signing back into the browser

`--test` preflights without `--passive` can heal and persist refreshed cookies. Add `--passive` when the check must be strictly read-only, including the failure-diagnosis workflow below.

`notebooklm status` reports selected-notebook context, not authentication.

Treat both auth files as bearer credentials: never print, log, or commit them. A master token is a durable full-account credential that survives password changes; use a dedicated account, protect it in a secret store and as `0600` on disk, and explicitly revoke it if exposed.

## [02]-[OPERATING_INVARIANTS]

Discovery and mutation commands run with `--json`, and each run keeps the full UUID its envelope returns and waits on it before chat or generation:

| [INDEX] | [COMMAND]              | [KEEP]                        | [BEFORE_USE]                                       |
| :-----: | :--------------------- | :---------------------------- | :------------------------------------------------- |
|  [01]   | `create`               | `.notebook.id`                | Nothing                                            |
|  [02]   | `source add`           | `.source.id`                  | `source wait`, exit 0 and `status == "ready"`      |
|  [03]   | Asynchronous generator | `.task_id`                    | `artifact wait <task_id> -n <notebook_id>`, exit 0 |
|  [04]   | `generate mind-map`    | `mind_map`, `note_id`, `kind` | Nothing, the result arrives finished               |

1. Automation and concurrent runs pass `-n/--notebook <id>` on every notebook command, never `notebooklm use`
2. Concurrent runs each set their own `NOTEBOOKLM_PROFILE=agent-<id>`, which keeps context and profile writes apart
3. New profiles start without credentials: copy in `master_token.json`, create their storage first, and share no writable `storage_state.json`
4. `source wait` handles transient `error` rows of media sources, so runs read its exit code and final status alone
5. Downloads name the exact artifact with `-a <artifact_id> -n <notebook_id>`, never the latest visible one
6. Overlapping research runs pass `--run-id <research_run_id>`
7. Wait and download run as one sequential job that downloads after the wait exits 0
8. Runs background a job only through a host's background facility, else run it in the foreground or return its exact commands with their IDs

## [03]-[AUTHORIZATION_BOUNDARIES]

Safe inspection and explicitly requested creation, source addition, chat, and prompt suggestion can run directly. Diagnose failures with read-only commands before attempting recovery.

Obtain confirmation immediately before an action when it was not already clearly authorized:
- Destructive commands: notebook/source/note/artifact/label/profile deletion, sharing removal, logout, clear, research cancellation, and `ask --new`
- `language set`, because the default mode changes the account-global output language (prefer a generation command's `--language` override)
- Generation or long foreground waits, which can take minutes and be rate-limited
- Downloads, which write files
- `research wait --import-all`, which imports sources
- `ask --save-as-note` and `history --save`, which create notes

User intent, not the presence of a CLI prompt, is the authorization boundary. After authorization, pass `--yes`/`-y` where supported. Most destructive JSON commands refuse to prompt without it, but some, including `ask --new --json` and `share remove --json`, execute without prompting. Never treat prompt absence as consent.

`research cancel` is fire-and-forget. After an authorized cancellation, verify the exact run with `notebooklm research status -n <notebook_id> --run-id <research_run_id> --json`.

## [04]-[COMMAND_DISCOVERY]

Use the installed CLI's help as the version-matched source of truth instead of guessing flags:

```bash
notebooklm --help
notebooklm source --help
notebooklm research --help
notebooklm generate --help
notebooklm artifact --help
notebooklm download --help
```

Also inspect `notebooklm --version` and drill down to the exact command, such as `notebooklm generate audio --help`, whenever its help differs from this skill.

Common operations:

| [INDEX] | [GOAL]                     | [COMMAND]                                                                                                |
| :-----: | :------------------------- | :------------------------------------------------------------------------------------------------------- |
|  [01]   | Check compute usage        | `notebooklm usage --json`; `notebooklm usage --categories` for category availability and estimated costs |
|  [02]   | List or create notebooks   | `notebooklm list --json`; `notebooklm create "Title" --json`                                             |
|  [03]   | Add and wait for a source  | `notebooklm source add <input> -n <nb> --json`; `notebooklm source wait <src> -n <nb> --json`            |
|  [04]   | URL recovery               | `notebooklm source add <url> --fallback-fetch`                                                           |
|  [05]   | Chat                       | `notebooklm ask "question" -n <nb> --json`                                                               |
|  [06]   | Research                   | `notebooklm source add-research "query" -n <nb> --mode fast --json` (`deep` is also supported)           |
|  [07]   | List or wait for artifacts | `notebooklm artifact list -n <nb> --json`; `notebooklm artifact wait <id> -n <nb> --json`                |
|  [08]   | Generate                   | `notebooklm generate <type> ... -n <nb> --json`                                                          |
|  [09]   | Download                   | `notebooklm download <type> <path> -n <nb> -a <artifact> --json`                                         |

For the full surface, consult the installed command help or, when available, the [CLI reference](https://github.com/teng-lin/notebooklm-py/blob/main/docs/cli-reference.md). For application code, use the baseline below and, when available, the [Python API guide](https://github.com/teng-lin/notebooklm-py/blob/main/docs/python-api.md).

## [05]-[SOURCE_TO_ARTIFACT]

Keep `{notebook_id}`, every `{source_id}`, and `.task_id` as `{artifact_id}` from JSON output:

Explicit requests for this completed workflow authorize its normal prerequisite waits, requested generation, and requested output file. Confirm only work the request leaves unauthorized.

1. `notebooklm create "Research: topic" --json`
2. `notebooklm source add <input> -n {notebook_id} --json` for each input
3. Once the foreground wait is authorized, run `notebooklm source wait {source_id} -n {notebook_id} --timeout 600 --json` for every captured source
4. Once generation is authorized, run `notebooklm generate audio "<instructions>" -n {notebook_id} -s {source_id} --json` with one `-s` per source
5. Once the foreground wait is authorized, run `notebooklm artifact wait {artifact_id} -n {notebook_id} --timeout 1200 --json`
6. Once the output write is authorized, run `notebooklm download audio ./podcast.m4a -a {artifact_id} -n {notebook_id} --json`

For analysis without generation, replace steps 4-6 with an ID-pinned chat command only after every source is ready:

```bash
notebooklm ask "Summarize the key arguments" -n {notebook_id} --json
```

## [06]-[DEEP_RESEARCH]

Deep research can take 15-30+ minutes. Start it non-blocking and retain `.poll_task_id // .task_id` as `{research_run_id}`:

```bash
notebooklm source add-research "query" -n {notebook_id} --mode deep --no-wait --json
```

Import only after explicit authorization, pinning both IDs:

```bash
notebooklm research wait -n {notebook_id} --run-id {research_run_id} \
  --import-all --timeout 1800 --json
```

With `--import-all`, `--timeout` is a per-phase budget for polling and import retry, so this example can consume roughly 3600 seconds of host wall time.

Retain newly created source IDs from `.imported_sources[].id` and wait for readiness before later chat or generation.

## [07]-[PYTHON_API]

When the full API guide is unavailable, use the installed typed API and its docstrings; do not guess method names. Keep the same IDs and readiness gates as the CLI workflow:

```python
import asyncio

from notebooklm import NotebookLMClient


async def main(url: str) -> None:
    async with NotebookLMClient.from_storage() as client:
        notebook = await client.notebooks.create("Research: topic")
        source = await client.sources.add_url(notebook.id, url)
        await client.sources.wait_until_ready(notebook.id, source.id, timeout=600)

        answer = await client.chat.ask(
            notebook.id, "Summarize the key arguments", source_ids=[source.id]
        )
        print(answer.answer)

        task = await client.artifacts.generate_audio(
            notebook.id,
            source_ids=[source.id],
            instructions="Focus on the key arguments",
        )
        final = await client.artifacts.wait_for_completion(notebook.id, task.task_id, timeout=1200)
        if not final.is_complete:
            raise RuntimeError(f"Generation ended with {final.status}: {final.error}")
        await client.artifacts.download_audio(
            notebook.id, "./podcast.m4a", artifact_id=task.task_id
        )


asyncio.run(main("https://example.com"))
```

`NotebookLMClient.from_storage()` is an async context manager and is not awaited. A client is re-entrant on one event loop but is not thread-safe; create one client per loop. Public namespaces include `notebooks`, `sources`, `chat`, `research`, `artifacts`, `mind_maps`, `notes`, `settings`, `sharing`, `labels`, and `collections`. Apply the authorization boundaries above before running state-changing, long-running, or file-writing calls.

## [08]-[GENERATION_NOTES]

Available generators include `audio`, `video`, `slide-deck`, `infographic`, `report`, `mind-map`, `data-table`, `quiz`, and `flashcards`. Inspect `notebooklm generate <type> --help` because formats, styles, source selection, language, and retry support vary by type.

Keep these non-obvious distinctions:
- Interactive mind maps (`--kind interactive`, the default) run asynchronously, and the CLI polls them to completion before it returns
- Note-backed mind maps (`--kind note-backed`) finish synchronously on the server and can ignore `--instructions`, which interactive maps apply
- `generate video --format cinematic` ignores `--style`, requires Google AI Ultra, and can take roughly 30-40 minutes
- Slide decks have no orientation flag: request portrait in the description (`9:16 portrait`), as slide revision cannot change orientation
- For a custom report, pass the prompt as the positional description with `--format custom`; `--append` applies only to built-in report formats

For prompts too long or awkward for shell quoting, use `--prompt-file PATH` on `ask`, `source add-research`, and supported generators. It contains prompt text; upload source documents with `source add` instead.

## [09]-[OUTPUT_AND_CITATIONS]

Use JSON structurally rather than parsing human output. Common lifecycle values are:
- Sources: `unknown`/`preparing`/`processing` -> `ready` or `error`; proceed only on `ready`
- Artifacts: `pending`/`in_progress` -> `completed`, `failed`, or `removed`; download only on `completed`, and `not_found` can be listing lag

Chat JSON includes `answer`, `conversation_id`, and `references[].source_id`. A reference's `start_char`/`end_char` are UTF-16 offsets into the structured source document, not flat `SourceFulltext.content`. In Python, use `from notebooklm import resolve_chat_reference_passage`, then call `await resolve_chat_reference_passage(client, notebook_id, reference)`; it uses the exact document range and falls back to `find_citation_context()` when necessary.

## [10]-[FAILURE_HANDLING]

On failure, run safe read-only diagnosis first:

```bash
notebooklm auth check --test --passive --json
notebooklm list --json
notebooklm source list -n {notebook_id} --json
notebooklm artifact list -n {notebook_id} --json
notebooklm research status -n {notebook_id} --run-id {research_run_id} --json
```

Inspect only the commands relevant to the failed workflow. Do not mutate state during diagnosis.

- Exit codes: 0 success, 1 expected failure or an `artifact wait` or `research wait` timeout, 2 a `source wait` timeout
- Branch on exit code first: JSON failures print `{error, code, message}`, and waits print envelopes (`{"status": "timeout", "error": "..."}`)
- On auth failure, revalidate `checks.token_fetch`; log in only if it is not `true`
- On a wait timeout, report it and inspect the exact source, artifact, or research run
- Rate-limited and failed generations keep their task ID and retry only on the user's approval, never in a loop, reading `artifact retry --help` first
- On a protocol error, record the installed version, command, IDs, and redacted error, search upstream issues if online, and invent no workaround

Keep progress updates brief and include the relevant returned ID. Never expose credential contents.

## [11]-[SKILL_INSTALLATION]

If this file is already inside an agent skill directory, the skill itself is installed. Otherwise:
- `notebooklm skill install` installs or updates supported local skill targets
- `notebooklm skill package` builds an uploadable archive for sandboxed agent environments
- `notebooklm skill status --json` reports installed versions and `content_mismatch`
