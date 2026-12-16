---
name: google
description: "Use when choosing a Google account, working in signed-in Chrome or Workspace, running Colab jobs, or calling Gemini, Drive, NotebookLM and Google Cloud"
---

# [TOOL_GOOGLE]

Choose the account that owns the content or the one the owner names. Keep that identity through the job, including retries and downloads.

[REFERENCES]:
- [01]-[CHROME](references/chrome.md): Connect to signed-in Chrome and work with pages, settings, flags and extensions
- [02]-[COLAB](references/colab.md): Choose a model in Pi or T3, run code through Colab MCP, transfer files and release a GPU

## [01]-[ACCOUNTS]

- `google` lists account names and services. `google <account> <command> …` selects an identity for one process
- The same name selects `gcloud --configuration`, `gog -a`, `notebooklm -p` and the Colab state folder. Native flags override environment variables
- Use the `<account>_` prefix on the `notebook` and `colab` MCP servers. Each prefix uses that account's application default credentials (ADC)
- `google <account> open <site>` requests a browser identity. Read the avatar before editing, since the browser can keep another sign-in
- The owner chooses the Antigravity instance in T3. Notebook, Gemini app and Antigravity limits stay with each account
- `google <account> gwscli drive …` uses the Drive grant. Other `gwscli` services and GAM use their own Workspace sign-ins
- `gog auth alias list` maps names to addresses. A Workspace alias can act through domain-wide delegation
- A file shared with several accounts can appear in each search. Use the owner field or the shared drive and intended collaborator to choose the writer
- Use `search:notebooklm` for notebooks, sources, grounded chat and Studio

### [01.1]-[SIGN_IN]

- `gcloud config configurations describe <account>` gives the email and quota project used by `google <account> login`
- For a new account create its named gcloud configuration, sign in with `gcloud auth login` and set its project there
- `gog auth alias set <account> <email>` binds an existing sign-in. NotebookLM profiles need their own sign-in
- `google <account> login` requests the account's Colab and Notebook scopes. The default Cloud ADC stays separate
- Drive tools need one more grant: `google <account> login <client.json>` with a desktop OAuth client marked **Use this client for an AI-powered agent**, then a `drive` MCP server running `google mcp drive`
- Include Drive on later sign-ins to keep its scope. Enable `drive.googleapis.com` and `drivemcp.googleapis.com` in the client project
- For a shared drive search, use `parentId` for one folder or `ancestors` for a tree. The Drive MCP query uses `title contains` for names
- Developer Knowledge takes `GOOGLE_DEVELOPER_KNOWLEDGE_API_KEY` in Claude and Codex. Antigravity runs `google mcp docs` on the default ADC, which needs `developerknowledge.googleapis.com` enabled in its quota project
- Reload the MCP client after adding an account. A missing prefix means no tools loaded for that account. Resolve its grant and API access first

## [02]-[ROUTING]

| [INDEX] | [JOB]                                          | [TOOL]                                              |
| :-----: | :--------------------------------------------- | :-------------------------------------------------- |
|  [01]   | Find a file, read its content or change access | Drive MCP, starting with `<account>_search_files`     |
|  [02]   | Mail, calendars and documents                  | Connected Workspace services or `gwscli`             |
|  [03]   | Split Inbox, reminders and shared threads      | Superhuman MCP                                      |
|  [04]   | Chat, Keep, Groups, users and org units        | `gog -a <workspace>`                                 |
|  [05]   | Aliases, licenses, domains, devices, bulk work | GAM                                                 |
|  [06]   | Discovery methods and delegated policy writes  | `google <account> gog api call`                       |
|  [07]   | Cloud projects, IAM, buckets and BigQuery      | `google <account> gcloud` or `google <account> bq`    |
|  [08]   | Read synchronized file bytes                   | CloudStorage mount. Native Docs files are stubs      |
|  [09]   | Slide appearance                               | Slides connector thumbnail under the file's account |
|  [10]   | YouTube media and transcripts                  | `yt-dlp` and Gemini Notebook                         |
|  [11]   | CUDA jobs and interactive models               | Colab MCP for kernels, `pi-colab` or T3 for models   |
|  [12]   | Generation on API credit                       | `google <account> gemini-api`                         |

### [02.1]-[CLOUD_INVENTORY]

Run these commands under `google <account> gcloud` and carry the project ID through each read.

- `projects list` shows visible projects. `billing projects describe <project>` gives the billing link and its status
- `services list --project=<project>` lists enabled services. `endpoints services list --project=<project>` lists published services
- `asset search-all-resources --scope=projects/<project>` needs the Cloud Asset API. Use the service's own list for unsupported types
- `services api-keys list --project=<project>` reads key metadata. Use Metrics Explorer for traffic, where Monitoring read charges can apply

### [02.2]-[GEMINI_JOBS]

- Run `google <account> gemini-api models list` for live availability. The command sends the account name in `x-bf-api-key` to the gateway
- Bare `gemini-api` uses the first configured payer. For files, caches, batches and interactions, record the explicit payer with the resource ID
- Submit, poll, resume and download under that same payer. After a lost reply, look up the job before issuing a second paid request
- The CLI uses `/genai_passthrough` for the full API. A pinned request stays on its project, including when the provider refuses it
- Unpinned inference through `/genai`, `/openai/v1` or `/anthropic` can draw another key on a recognized refusal. The gateway cannot read grant balances
- Read the key project's billing link and AI Studio balance. The account's default Cloud project can differ, and usage estimates omit payment source

## [03]-[DISCOVERY]

Installed clients print their own contracts:
- `gwscli <service> <tool> --help` describes a Workspace tool, `--show-scopes` its authorizations
- `GOG_HELP=agent gog --help` prints the automation contract and exit codes, `gog schema <command path> --json` one command's flags and output
- `gog schema --json` without a path prints every command at once, a size no context holds
- Exit codes decide the next step: 3 empty, 4 auth, 5 not found, 6 denied, 7 rate limited, 8 retryable
- GAM syntax sits in `GamCommands.txt` beside its binary: `gam=${ readlink -f "${ type -P gam;}";} && rg '<command>' "${gam%/*}/GamCommands.txt"`
- GAM `ERROR: Invalid argument` -> a word sits out of order, compare the command with its `GamCommands.txt` line

## [04]-[OUTPUT]

Workspace MCP returns each tool's declared result, and `gog` and GAM print shapes of their own:
- `gog` JSON renames API fields (`email` and `admin` for `primaryEmail` and `isAdmin`), so one record is read before `--select` names fields
- `raw` subcommands and `--raw` flags print the API's own shape
- `--results-only` drops `nextPageToken`, `--all` reads every page, `gmail search --count` totals a query, `--ids-only` skips per-thread fetches
- Bulk Gmail reads meet per-user quota as exit 7 (`rateLimitExceeded`), smaller pages and a pause clear it
- GAM `print ... formatjson` prints CSV of key columns and one `JSON` column, which `duckdb` reads through `read_csv` and `json` functions
- GAM `info` and `show` with `formatjson` print JSON

## [05]-[EDITS]

Direct `gog` edits choose a stable document anchor or object ID before changing content:
- Docs: `docs update --at '<text>'` replaces a match, `--occurrence <n>` picks one, `docs find-range` prints UTF-16 ranges for `--replace-range`
- Docs: `docs cat` reads the default tab alone, `--all-tabs` reads every tab, `docs list-tabs` names tab IDs that `--tab` takes on reads and writes
- Docs: `docs write --markdown --replace --tab <tab>` replaces a whole tab with formatted content, `docs update --markdown` inserts and keeps the tab
- Slides: element object IDs come from `slides raw`, `slides read-slide` prints text without them
- Sheets: `sheets batch-update --data-json @<file>` sends every range in one request
- `api call` non-GET methods take `--allow-write --force`, Drive `about.get` takes `--params '{"fields":"*"}'`
- Gmail `reply` and `reply-all` inherit subject and quote, `--to`, `--cc`, and `--bcc` add recipients and `--remove` drops one

## [06]-[REAUTH]

Personal OAuth reauth requests each scope the stored token holds, and gog's listener flow ends by itself once the owner approves in the signed-in Chrome:

```bash
eval "${ gog auth list --json --no-input | jq -r --arg account '<account>' \
    '.accounts[] | select(.email == $account) | @sh "services=\(.services | join(",")) scopes=\(.scopes | join(","))"';}"
gog auth add <account> --services "${services}" --extra-scopes "${scopes}" --force-consent --dry-run --json --no-input
gog auth add <account> --services "${services}" --extra-scopes "${scopes}" --force-consent --timeout 30m --no-input
```

- `--dry-run` prints the scopes a consent requests, which equal the stored ones before the consent runs
- Read-only Gmail tokens take `--gmail-scope readonly`, narrowed Drive ones `--drive-scope <mode>`, and `--services all-user` adds and drops scopes
- Consent runs as a background task, gog opening the page in front and exiting once Google redirects to its local listener
- Exit 0 prints `email` and the account, a wrong account exits `authorized as <other>, expected <account>` and stores nothing
- `--timeout` bounds the wait, which is 2 minutes without it
- Hosts with no browser take `--remote --step 1`, then `--step 2 --auth-url <callback URL>` within 10 minutes of step 1
- Unverified app screen -> `Continue` is the low-emphasis link, `Back to safety` aborts
