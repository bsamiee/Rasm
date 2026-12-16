---
name: notebooklm
description: "Use when working with Gemini Notebook or NotebookLM accounts, sources, grounded chat, research, Studio artifacts and sharing through Google's hosted MCP server or the notebooklm CLI"
---

# [SEARCH_NOTEBOOKLM]

Start on Google's `notebook` MCP server. Use the account that owns the notebook or the collaborator the owner chose. Keep its name with every notebook, source and task ID.

## [01]-[HOSTED_TOOLS]

- `google` lists account names. Use `<account>_list_notebooks` with `filter` set to `notebook.is_owner = true` for owned notebooks
- For notebooks shared with the chosen collaborator, set `notebook.is_owner = false`. Follow every `nextPageToken` before creating a replacement
- Pass `notebooks/<id>` to `<account>_get_notebook`. Rename with `<account>_update_notebook` and `updateMask` set to `displayName`
- Create under the intended owner with `<account>_create_notebook` and `notebook.displayName`. Save the returned resource name as `parent`
- `<account>_create_source` takes a URL, YouTube link, text or Markdown. `<account>_upload_source` takes up to 4 MiB of file data
- Use the [REST upload](https://developers.google.com/notebook/docs) for larger files up to 200 MiB. Keep file bytes out of chat
- `<account>_get_source` takes the full source name. Wait for `ACTIVE` before asking questions. Inspect `FAILED` before adding another copy
- `<account>_list_sources` reads a notebook's sources. Use it to reconcile an interrupted write before repeating it
- The hosted tools require a personal account that has opened Gemini Notebook, the `notebook` OAuth scope and `notebook.googleapis.com` enabled
- Use `tool:google` for ADC sign-in, account selection and Drive

## [02]-[CLI_ACCESS]

For chat, Studio, research, sharing and Drive imports, use `google <account> notebooklm` with `--json` and full IDs. This client uses a separate web sign-in. Carry the ID part of each hosted resource name into the CLI.

- `notebooklm profile list --json` shows local profiles. Match the profile email to the intended account before opening its notebook
- `notebooklm -p <account> login` signs in that profile. A hosted MCP grant alone gives the CLI no web session
- `notebooklm -p <account> auth check --test --json` reports token fetch in `.checks.token_fetch`. `status` reports notebook context
- Serialize web commands on a profile. Concurrent cookie refreshes can invalidate one another
- `usage --json --categories` reports compute windows and costs. A limit belongs to the user running the action. Wait for its reset
- Collaborators have separate chat histories. Share only with intended recipients and keep the conversation on the chosen profile

## [03]-[IDS_AND_WAITS]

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

## [04]-[SOURCES]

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

## [05]-[CHAT]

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

## [06]-[RESEARCH]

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

## [07]-[STUDIO]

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

## [08]-[SHARING]

- `share status --json` reports public state, the share URL, and each user's permission
- `share add <email> -p viewer` or `editor` emails the user unless `--no-notify`, and `-m` adds a message
- `share public --enable` opens read access to anyone holding the link, and `share view-level chat` limits viewers to chat
- `share update` changes a user's permission, and `share remove` revokes it
- `collection` commands group notebooks across the account, and deleting a collection keeps its notebooks
- `note create --content -` reads note text from stdin, and `note save` replaces a note's content

## [09]-[EFFECTS]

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

## [10]-[PYTHON_API]

`NotebookLMClient` keeps the CLI's IDs and readiness gates:

```python
from expression import Error, Ok, Result
from notebooklm import NotebookLMClient


async def podcast(account: str, url: str) -> Result[tuple[str, str], str]:
    async with NotebookLMClient.from_storage(profile=account) as client:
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

```

- `from_storage(profile=..., backend=...)` is an async context manager, never awaited, and a client serves one event loop and no threads
- Namespaces are `notebooks`, `sources`, `chat`, `research`, `artifacts`, `mind_maps`, `notes`, `settings`, `sharing`, `labels`, `collections`, `live`
- `keepalive=<seconds>` rotates cookies inside a long-lived web client
- `client.live.connect(notebook_id)` opens Live Voice on the Android backend, `send_audio` taking 16 kHz PCM and `events()` yielding audio and text
- `client.raw` calls wire methods no namespace covers, by Google's method IDs and schemas, which change without notice

## [11]-[FAILURES]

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
