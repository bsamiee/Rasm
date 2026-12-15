---
name: google
description: "Use when work reads or writes any Google account or service (Gmail, Calendar, Drive, Docs, Sheets, Slides, Contacts, Tasks, Forms, Chat, Keep, YouTube, Apps Script, Cloud APIs, Colab, Workspace admin) or drives the owner's signed-in Chrome, web and chrome:// pages alike, covering account routing across gog, GAM, colab, and Drive mounts, output shapes, edits, misleading errors, and Chrome settings, flags, and extensions through chrome-devtools"
---

# [TOOL_GOOGLE]

Use the owner's connected Workspace service or Google's Workspace MCP for agent work on mail, calendars and documents. Use `gwscli` for Google's terminal interface, `gog` for direct user commands and data jobs, GAM for tenant administration and `gcloud` for infrastructure. A mounted native Google document is a pointer.

[REFERENCES]:
- [01]-[CHROME](references/chrome.md): Connection, pages, settings, flags, and extensions of the owner's signed-in Chrome
- [02]-[COLAB](references/colab.md): Isolated multi-account ADC auth, GPU gates, staging, loopback SSH tunnels, and teardown for `colab` CLI

## [01]-[ACCOUNTS]

On Forge, `gslot open` lists browser destinations. A slot requests a browser identity only for the named services. Confirm the avatar inside the app. `gslot chat` separates the browser, the project for one conversation and the monthly Gemini API default. Pick a project with capacity before starting work and keep a job on it through retrieval.

For operator commands, `gog auth list` names each account and its alias.
- `gslot exec <slot> -- <command>` sets the Cloud configuration, `GOG_ACCOUNT` and `GOOGLE_SLOT` for one process. General clients can receive the selected Gemini key. The Cloud, BigQuery, gog and Colab commands skip it
- `gwscli` owns its Workspace sign-in independently. Run it directly. Inspect a tool's arguments and required scopes before use. [Google Workspace CLI](https://developers.google.com/workspace/guides/workspace-cli)
- No `-a` -> `GOG_ACCOUNT`, else the default `gog auth manage` sets, else the only stored token, else exit 2 with `missing --account`
- `-a <workspace>` -> Workspace account alias, a service account with domain-wide delegation and no OAuth
- Chat, Keep, Groups, Admin, directory, Drive labels, and Gmail delegates answer under a Workspace alias alone, a personal account refuses them
- `gcloud auth login --update-adc` signs in `gcloud` and application-default credentials in one consent, held by grant `Google Cloud SDK`
- `gcloud auth application-default set-quota-project <project>` follows each sign-in, which clears the quota project client libraries bill
- Organizations Google gave a 16-hour Cloud session default show it on no Admin console page or Policy API setting
- `gcloud access-context-manager cloud-bindings create --group-key` with `sessionLengthEnabled: false` per app lifts it for a group's members
- Google connectors of claude.ai reach the account they signed in with alone, a file of another account through them returns `Permission denied`
- `~/Library/CloudStorage/GoogleDrive-<email>/` holds `My Drive` and `Shared drives` of each account as plain files, native Docs files as stubs

Errors naming a missing token or `gog auth add` have causes other than an expired token:
- `GOG_KEYRING_PASSWORD` absent -> row `keyring.password` of `gog auth doctor --check --json --no-input` names it, and the variable fixes it
- `api call` under a Workspace alias -> scope asked is outside the delegation, `--scope` names a delegated scope the method accepts
- Expired or revoked personal token -> browser reauth in [06]-[REAUTH]

## [02]-[ROUTING]

| [INDEX] | [JOB]                                                         | [TOOL]                        | [REASON]                               |
| :-----: | :------------------------------------------------------------ | :---------------------------- | :------------------------------------- |
|  [01]   | Workspace mail, calendars, files and documents                | Workspace MCP or `gwscli`     | Agent methods and scopes by service    |
|  [02]   | Chat, Keep, Groups, users, org units                          | `gog -a <workspace>`          | Workspace services under delegation    |
|  [03]   | Aliases, licenses, domains, devices, reports, tokens          | GAM                           | `gog admin` holds none of them         |
|  [04]   | Other users' mail settings, calendar ACLs, bulk CSV changes   | GAM                           | Admin-side and bulk across users       |
|  [05]   | Policy writes                                                 | `gog -a <workspace> api call` | GAM OAuth holds read-only policy scope |
|  [06]   | Discovery API for a direct data job                           | `gog api call`                | Granted method and quota project       |
|  [07]   | Cloud projects, IAM, API enablement, buckets, BigQuery        | `gcloud`, `bq`                | Typed commands and short-lived tokens  |
|  [08]   | Reading a Drive file's bytes                                  | CloudStorage mount            | No API call                            |
|  [09]   | Visual check of a slide                                       | Slides connector thumbnail    | Connector account's files alone        |
|  [10]   | YouTube download, transcript                                  | `yt-dlp`, Gemini Notebook     | `gog youtube` holds no media           |
|  [11]   | Read status, Split Inbox, snippets, reminders, shared threads | `superhuman-mail` MCP         | Superhuman state Gmail lacks           |
|  [12]   | Chrome pages, settings, flags, extensions                     | `chrome-devtools`             | Owner's profile and `chrome://` pages  |
|  [13]   | GPU sessions, interactive model and Mac tools                 | `colab`, `gslot colab --pi`   | One runtime per attended task          |
|  [14]   | Gemini Notebook libraries, sources and quota                  | `gslot notebook <slot>`       | Separate library and profile owners    |

## [03]-[DISCOVERY]

Read the contract for the installed client.
- `gwscli drive read_file_content --help` describes the Workspace tool. Use `--show-scopes` for its authorizations. [Google Workspace tools](https://developers.google.com/workspace/guides/mcp-server-tools)
- `GOG_HELP=agent gog --help` prints the automation contract and exit codes, `gog schema <command path> --json` one command's flags and output
- `gog schema --json` without a path prints every command at once, a size no context holds
- Exit codes decide the next step: 3 empty, 4 auth, 5 not found, 6 denied, 7 rate limited, 8 retryable
- GAM syntax sits in `GamCommands.txt` beside its binary: `gam=${ readlink -f "${ type -P gam;}";} && rg '<command>' "${gam%/*}/GamCommands.txt"`
- GAM `ERROR: Invalid argument` -> a word sits out of order, compare the command with its `GamCommands.txt` line

## [04]-[OUTPUT]

The examples below use `gog` or GAM. Workspace MCP returns each tool's declared result.
- `gog` JSON renames API fields (`email` and `admin` for `primaryEmail` and `isAdmin`), so one record is read before `--select` names fields
- `raw` subcommands and `--raw` flags print the API's own shape
- `--results-only` drops `nextPageToken`, `--all` reads every page, `gmail search --count` totals a query, `--ids-only` skips per-thread fetches
- Bulk Gmail reads meet per-user quota as exit 7 (`rateLimitExceeded`), smaller pages and a pause clear it
- GAM `print ... formatjson` prints CSV of key columns and one `JSON` column, which `duckdb` reads through `read_csv` and `json` functions
- GAM `info` and `show` with `formatjson` print JSON

## [05]-[EDITS]

For a direct `gog` job, choose a stable document anchor or object ID before changing content.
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
