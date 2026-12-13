---
name: notebooklm
description: "Use when work drives Gemini Notebook (formerly NotebookLM) through the notebooklm CLI, its async Python client, or its MCP server, covering authentication, profiles, sources, grounded chat, research, Studio artifacts, sharing, and failures"
---

# [SEARCH_NOTEBOOKLM]

notebooklm-py drives Gemini Notebook, formerly NotebookLM, over Google's private web RPC or Android gRPC API. One core serves four interfaces, and agents run the CLI with `--json` and full IDs:

| [INDEX] | [INTERFACE] | [ENTRY]             | [EXTRA]  | [USE]                                                       |
| :-----: | :---------- | :------------------ | :------- | :---------------------------------------------------------- |
|  [01]   | CLI         | `notebooklm`        | None     | Agent runs, each command with `--json`                      |
|  [02]   | Python      | `NotebookLMClient`  | None     | Application code, async, one client per event loop          |
|  [03]   | MCP         | `notebooklm-mcp`    | `mcp`    | Hosts calling tools, configured by `notebooklm mcp install` |
|  [04]   | REST        | `notebooklm-server` | `server` | Experimental localhost `/v1` API behind a bearer token      |

## [01]-[INSTALLATION]

`uv tool install "notebooklm-py[browser,cookies,headless,mcp]"` installs the CLI with the extras most work needs, and each extra adds one capability:

| [INDEX] | [EXTRA]       | [ADDS]                                                       |
| :-----: | :------------ | :----------------------------------------------------------- |
|  [01]   | `browser`     | Playwright sign-in for `login`                               |
|  [02]   | `cookies`     | `--browser-cookies` reads of an installed browser            |
|  [03]   | `headless`    | Master-token sign-in with no browser per session             |
|  [04]   | `android`     | Android gRPC backend                                         |
|  [05]   | `mcp`         | `notebooklm-mcp` server                                      |
|  [06]   | `server`      | `notebooklm-server` REST API                                 |
|  [07]   | `markdown`    | HTML-to-Markdown conversion of fetched pages and source text |
|  [08]   | `impersonate` | `curl-cffi` transport presenting a browser TLS fingerprint   |

Extra `all` pulls the package's test and lint tooling, so extras are named one by one.

## [02]-[AUTHENTICATION]

Each sign-in route writes the selected profile's credentials:

| [INDEX] | [ROUTE]         | [COMMAND]                                                                | [FITS]                              |
| :-----: | :-------------- | :----------------------------------------------------------------------- | :---------------------------------- |
|  [01]   | Browser sign-in | `notebooklm login`, `--browser chrome` where bundled Chromium crashes    | Machine with a display              |
|  [02]   | Browser cookies | `notebooklm login --browser-cookies chrome::<profile> --account <email>` | Machine already signed in to Google |
|  [03]   | Master token    | `notebooklm login --master-token --account <email>`                      | Unattended runs, Android backend    |
|  [04]   | Cookie import   | `notebooklm auth import-cookies <file>`                                  | Storage state or cookie JSON        |

- `auth inspect --browser chrome -v` lists the accounts a browser holds and the browser profile of each, writing nothing
- `login --browser-cookies <browser> --all-accounts` writes one profile per signed-in account, named from its email
- Master tokens take one browser sign-in, then mint web cookies with no browser, and stay valid across password changes until revoked
- CI writes a master token to the profile's `master_token.json`, then runs `notebooklm auth refresh` to mint `storage_state.json`
- `NOTEBOOKLM_AUTH_JSON` holds a storage state inline for one process, which skips cookie recovery and blocks `login`

`notebooklm auth check --test --json` proves a token fetch, passing on `.status == "ok"` with `.checks.token_fetch == true`. `--passive` keeps it read-only: no refresh command, cookie rotation, or file write. `notebooklm status` reports notebook context, never authentication.

Google rotates the `__Secure-1PSIDTS` cookie, so cookies of an idle profile go stale:
- `notebooklm auth refresh --verify` rotates them and proves a token fetch, run every 15 to 20 minutes as its help states
- `auth refresh --browser-cookies <browser>` reads fresh cookies from a browser signed back in
- `NOTEBOOKLM_REFRESH_CMD` names a command run for fresh cookies at startup, and `NOTEBOOKLM_REFRESH_CMD_MIDSESSION=1` runs it mid-session too
- `notebooklm doctor --fix` repairs profile folders and legacy file locations with no network call

## [03]-[PROFILES]

Profiles sit under `~/.notebooklm/profiles/<name>/`, or under `NOTEBOOKLM_HOME`, each with its own cookies, master token, and notebook context:
- `-p <name>` or `NOTEBOOKLM_PROFILE` selects one, and `profile list` prints each with its status
- Concurrent agents each set `NOTEBOOKLM_PROFILE=agent-<id>` or their own `NOTEBOOKLM_HOME`, as runs sharing one `storage_state.json` race
- New profiles start empty, and a copied `master_token.json` followed by `auth refresh` gives them cookies
- `--backend android` or `NOTEBOOKLM_BACKEND=android` selects the gRPC backend, which needs the `android` extra and a master token
- Play Books sources and quiz `--question-types` work on the web backend alone, Live Voice on the Android backend alone
- `usage --json` reads five-hour and weekly compute use with reset times, and `--categories` adds each category's availability and cost

## [04]-[IDS_AND_WAITS]

Notebook commands take `-n <notebook_id>` or `NOTEBOOKLM_NOTEBOOK`, as `use` writes context that every run of the profile reads. IDs accept unique prefixes, and automation keeps the full IDs JSON returns:

| [INDEX] | [COMMAND]                       | [KEEP]                        | [WAIT]                                     |
| :-----: | :------------------------------ | :---------------------------- | :----------------------------------------- |
|  [01]   | `create`                        | `.notebook.id`                | None                                       |
|  [02]   | `source add`                    | `.source.id`                  | `source wait`, exit 0, `status == "ready"` |
|  [03]   | `source add-async`              | Each queued source ID         | `source wait` per ID                       |
|  [04]   | `generate <type>`               | `.task_id`                    | `artifact wait <task_id>`, exit 0          |
|  [05]   | `generate mind-map`             | `mind_map`, `note_id`, `kind` | None, result arrives finished              |
|  [06]   | `source add-research --no-wait` | `.poll_task_id // .task_id`   | `research wait --run-id <id>`              |

- One ID names a generation task and the artifact it becomes: `artifact poll` takes it before `artifact list` shows it, `artifact wait` once listed
- `source wait` exits 0 ready, 1 missing or failed, and 2 on timeout, and `artifact wait` and `research wait` exit 1 on timeout
- Sources move from `unknown`, `preparing`, or `processing` to `ready` or `error`, and runs proceed on `ready` alone
- Artifacts move from `pending` or `in_progress` to `completed`, `failed`, or `removed`, and a `not_found` right after generation is listing lag
- `source wait` waits through transient `error` rows of media sources, so runs read its exit code and final status alone
- Failed uploads leave a row at `preparing` that counts against the source limit, and `source list --status preparing` finds it
- Rows still uploading also read `preparing`, so a second `source list --status preparing` confirms a row before its delete
- Waits and downloads run as one sequential job that downloads after the wait exits 0
- Downloads name `-a <artifact_id>`, as the default picks the newest artifact of its type

## [05]-[SOURCES]

Each input kind has its own add command:

| [INDEX] | [INPUT]                         | [COMMAND]                                   | [BEHAVIOR]                                        |
| :-----: | :------------------------------ | :------------------------------------------ | :------------------------------------------------ |
|  [01]   | URL, YouTube, file, or text     | `source add <input>`                        | Type detected, `--type` overrides it              |
|  [02]   | Many URLs                       | `source add-async <url>...`                 | One call, never retried, `source list` reconciles |
|  [03]   | Docs, Slides, Sheets, Drive PDF | `source add-drive <file_id> <title>`        | Imported by reference, `source refresh` syncs     |
|  [04]   | Other Drive files               | `source add-drive-file <id or share URL>`   | Downloaded server-side and uploaded               |
|  [05]   | Purchased Play Books            | `source books`, then `source add-book <id>` | Web backend, exportable titles, US adults         |
|  [06]   | Text for an existing source     | `source append <source_id> <text or ->`     | Added at the end of its indexed text              |
|  [07]   | Sources of another notebook     | `source copy <ids> --to <notebook_id>`      | Prints each new ID beside its original            |

- `source add` takes a path that does not exist as inline text with a warning, which `--type text` silences
- `--fallback-fetch` recovers a URL Google failed to fetch as static text, and `--cleanup-on-failure` removes rows the failure left
- Private hosts (localhost, private ranges) need `--allow-internal`, and symlinked files need `--follow-symlinks`
- `--request-timeout <seconds>` raises the 30-second default for slow URLs and large files
- `source fulltext <id> -f markdown -o <file>` writes the whole indexed text, as text mode prints 2000 characters
- `source search "<query>" --limit <n>` returns ranked passages across sources with no chat turn
- `source guide <id>` prints the summary, keywords, and topics Google generated for one source
- `source stale <id> --json` reports freshness in `.stale` with exit 0 either way, and `source refresh` syncs a URL or Drive source
- `source clean --dry-run` lists the duplicate, failed, and access-blocked sources a run without it deletes
- `label generate` sorts unlabeled sources into topic labels, and `--scope all` deletes every label and regenerates them under new IDs
- `source list --label <name> --json` yields the source IDs that `-s` takes on chat and generation

## [06]-[CHAT]

- `ask` continues the notebook's last conversation, `-c <conversation_id>` another one, and `-s <source_id>` per source narrows grounding
- `ask --new` deletes the server-side conversation before asking, with no recovery, and `--json` skips its prompt
- JSON answers hold `answer`, `conversation_id`, and `references[]`, each with `source_id`, `start_char`, and `end_char`
- Reference offsets count UTF-16 units of the structured source, not `source fulltext` text, and `resolve_chat_reference_passage` returns the passage
- `--save-as-note` saves an answer as a note keeping its citation anchors, and `history --save` saves the conversation
- `configure --mode learning-guide`, `concise`, or `detailed` picks a preset, `--persona` and `--response-length` set custom ones
- Bare `configure` resets every chat setting to its default
- `suggest-next-steps` returns follow-up questions grounded in sources, ready for `ask`
- `suggest-prompts --mode <n>` writes prompts for one Studio surface (audio, video, quiz, flashcards, chat), and its help lists each number
- `summary --topics` prints the notebook summary with suggested topics

## [07]-[RESEARCH]

- `research discover "<query>"` returns ranked web sources and an overview in one call, recorded as a run `research import` reads
- `research discover --mode curious` lets the backend pick a topic for an empty query
- `source add-research "<query>" --from web` or `drive` with `--mode fast` or `deep` starts a run, and `deep` writes a report over many minutes
- `--no-wait` returns the run ID at once, `research status --run-id <id>` polls it, and `research wait --run-id <id>` blocks
- `research wait --import-all` and `research import --run-id <id>` add results, `--cited-only` keeps sources the report cites
- `research import` never waits: it imports a finished run and fails fast on a running one
- `--timeout`, 1800 seconds by default, applies to polling and to inspection after an unknown import result, so wall time reaches double
- Deep runs outlasting `--timeout` stop the CLI before import and leave the web app showing an "Add sources?" dialog
- Imports skip sources whose URL the notebook holds, except a deep run's report, which has no URL, and `--allow-duplicate` re-adds them
- Imports are sent once, so `source list` shows what an interrupted import added before a rerun
- Imported sources arrive in `.imported_sources[].id` and take `source wait` before chat or generation
- `research cancel <run_id>` takes the run ID `research status` prints, which for deep runs is the report ID and never the start task ID
- Cancels return no result, and `research status` shows a cancelled run as failed

## [08]-[STUDIO]

`generate <type>` starts each kind, and `download <type>` writes it:

| [INDEX] | [TYPE]         | [FORMATS]                                            | [OPTIONS]                                | [DOWNLOAD]           |
| :-----: | :------------- | :--------------------------------------------------- | :--------------------------------------- | :------------------- |
|  [01]   | `audio`        | `deep-dive`, `brief`, `critique`, `debate`           | `--length`                               | Audio file           |
|  [02]   | `video`        | `explainer`, `brief`, `short`                        | `--style`, `--style-prompt`              | Video file           |
|  [03]   | `slide-deck`   | `detailed`, `presenter`                              | `--length`                               | PDF or PPTX          |
|  [04]   | `revise-slide` | None                                                 | `--artifact <deck_id>`, `--slide` from 0 | Revised deck         |
|  [05]   | `infographic`  | None                                                 | `--orientation`, `--detail`, `--style`   | Image                |
|  [06]   | `report`       | `briefing-doc`, `study-guide`, `blog-post`, `custom` | `--append` on built-in formats           | Markdown             |
|  [07]   | `quiz`         | None                                                 | `--question-types`                       | JSON, Markdown, HTML |
|  [08]   | `flashcards`   | None                                                 | None                                     | JSON, Markdown, HTML |
|  [09]   | `mind-map`     | `interactive`, `note-backed` (`--kind`)              | `--instructions`                         | JSON node tree       |

- Types take `-s <source_id>` per source, `--language <code>`, `--prompt-file <path>`, `--retry <n>` against rate limits, and `--wait`
- `mind-map` takes `-s` and `--language` alone, and `revise-slide` takes neither
- Quizzes and flashcards take `--quantity`, `--difficulty`, and `--text-only`, which leaves out images from sources
- `--later` queues generation for the server to run hours later, returning status `scheduled`, and cinematic video refuses it
- `generate cinematic-video` renders Veo 3 footage in a fixed style, needs a Google AI Ultra plan, and runs 30 to 40 minutes
- Cinematic waits default to 3600 seconds, and `download video` writes cinematic videos too
- `download slide-deck` writes PDF, and `--format pptx` writes PPTX
- Slide decks take no orientation flag: description text (`9:16 portrait`) sets it, and `revise-slide` cannot change it
- Custom reports take the prompt as the description with `--format custom`, as `--append` extends built-in formats alone
- Studio no longer creates data tables: `ask` returns CSV text, and `download data-table` reads tables made before
- Interactive mind maps apply `--instructions`, note-backed maps can ignore them, and both download as one JSON node tree
- `language set` changes the default output language of the whole account, so single runs pass `--language`
- `artifact choices` prints each format's wire code and every report preset's full directive the account receives
- `artifact suggestions` proposes report topics, and `artifact get-prompt <id>` prints the prompt an artifact came from
- `artifact retry <id>` reruns a failed artifact under its ID, and a refusal for rate limit or quota exits non-zero
- `artifact export <id> --type docs --title <title>` writes an artifact to Google Docs, and `--type sheets` to Sheets
- `download <type> --all <folder>` writes every artifact of a type, `--name` matches titles loosely, and `--dry-run` lists them first
- `artifact copy <ids> --to <notebook_id>` copies artifacts, and `copy "<title>"` copies a notebook with its sources and artifacts
- `copy` never retries a lost answer, as the server can have made the copy, so `list` shows it before a rerun

## [09]-[SHARING]

- `share status --json` reports public state, the share URL, and each user's permission
- `share add <email> -p viewer` or `editor` emails the user unless `--no-notify`, and `-m` adds a message
- `share public --enable` opens read access to anyone holding the link, and `share view-level chat` limits viewers to chat
- `share update` changes a user's permission, and `share remove` revokes it
- `collection` commands group notebooks across the account, and deleting a collection keeps its notebooks
- `note create --content -` reads note text from stdin, and `note save` replaces a note's content

## [10]-[EFFECTS]

Commands reaching past their notebook or past undo:

| [INDEX] | [COMMAND]                                                   | [EFFECT]                                       |
| :-----: | :---------------------------------------------------------- | :--------------------------------------------- |
|  [01]   | `delete`, `source delete`, `artifact delete`, `note delete` | Removed with no recovery                       |
|  [02]   | `ask --new`                                                 | Deletes the current conversation               |
|  [03]   | `label generate --scope all`                                | Replaces every label and label ID              |
|  [04]   | `source clean`                                              | Deletes duplicate, failed, and blocked sources |
|  [05]   | `share add`, `share public --enable`                        | Emails a user, opens a public link             |
|  [06]   | `language set`                                              | Changes output language account-wide           |
|  [07]   | `auth logout`, `profile delete`                             | Removes saved credentials                      |

`--json` runs of `ask --new` and `share remove` skip their prompt, and other destructive commands refuse in JSON mode without `--yes`.

## [11]-[PYTHON_API]

`NotebookLMClient` keeps the CLI's IDs and readiness gates:

```python
import asyncio

from expression import Error, Ok, Result
from notebooklm import NotebookLMClient


async def podcast(url: str) -> Result[tuple[str, str], str]:
    async with NotebookLMClient.from_storage() as client:
        notebook = await client.notebooks.create("Research: topic")
        source = await client.sources.add_url(notebook.id, url)
        await client.sources.wait_until_ready(notebook.id, source.id, timeout=600)
        answer = await client.chat.ask(notebook.id, "Summarize the key arguments", source_ids=[source.id])
        task = await client.artifacts.generate_audio(notebook.id, source_ids=[source.id], instructions="Focus on the key arguments")
        match await client.artifacts.wait_for_completion(notebook.id, task.task_id, timeout=1200):
            case final if final.is_complete:
                return Ok((answer.answer, await client.artifacts.download_audio(notebook.id, "./podcast.m4a", artifact_id=task.task_id)))
            case final:
                return Error(f"{final.status}: {final.error}")


print(asyncio.run(podcast("https://example.com")))
```

- `from_storage(profile=..., backend=...)` is an async context manager, never awaited, and a client serves one event loop and no threads
- Namespaces are `notebooks`, `sources`, `chat`, `research`, `artifacts`, `mind_maps`, `notes`, `settings`, `sharing`, `labels`, `collections`, `live`
- `keepalive=<seconds>` rotates cookies inside a long-lived client, as the MCP server does with 600
- `client.live.connect(notebook_id)` opens Live Voice on the Android backend, `send_audio` taking 16 kHz PCM and `events()` yielding audio and text
- `client.raw` calls wire methods no namespace covers, by Google's method IDs and schemas, which change without notice

## [12]-[MCP_SERVER]

- `notebooklm mcp install claude-code`, `claude-desktop`, `cursor`, or `windsurf` writes a `uvx` server block and keeps other servers
- Tools take a notebook or source name or ID prefix, and `NOTEBOOKLM_MCP_STRICT_IDS=1` requires full IDs
- `studio_generate` returns a `task_id` that `studio_status` polls, and `chat_start` runs a long answer that `chat_status` reads
- Destructive and sharing tools return a `needs_confirmation` preview until called with `confirm=true`
- Errors arrive as `CODE: message (retriable=…)`, and `retriable` decides a retry
- `--transport http` serves on loopback, and binding another host needs `NOTEBOOKLM_MCP_ALLOW_EXTERNAL_BIND=1` and an auth secret
- External binds take `NOTEBOOKLM_MCP_TOKEN` as a bearer, or `NOTEBOOKLM_MCP_OAUTH_PASSWORD` with a base URL for claude.ai connectors
- `--profile` binds one profile, and `--profiles <names>` binds each named profile, which every tool call then picks by name
- `notebooklm-server` serves the same core as REST under `/v1` behind `NOTEBOOKLM_SERVER_TOKEN`, and its routes can change in a minor release

## [13]-[FAILURES]

Diagnosis reads state and changes none:

```bash
notebooklm auth check --test --passive --json
notebooklm source list -n <notebook_id> --json
notebooklm artifact list -n <notebook_id> --json
notebooklm research status -n <notebook_id> --run-id <run_id> --json
```

- Exit codes decide first: JSON failures print `{error, code, message}`, and waits print `{"status": "timeout", ...}`
- Auth failures rerun `auth check --test`, and sign-in repeats only where `.checks.token_fetch` is not `true`
- Rate-limited generations fail with `error_code` `USER_DISPLAYABLE_ERROR`, and `usage --categories` shows the compute left
- Failed generations keep their ID for one `artifact retry` per decision, never a loop
- `-vv` or `NOTEBOOKLM_LOG_LEVEL=DEBUG` logs each request with credentials redacted
- Protocol errors after a Google change start from `notebooklm --version` against the newest PyPI release, then the command and IDs
