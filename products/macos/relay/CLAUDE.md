# [RELAY]

Relay shows Claude, OpenAI, Antigravity, and Colab subscription usage and switches accounts in the menu bar.

## [01]-[STATE]

One store owns every trigger and account state change, views call it and provider clients return results to it:
- Views hold presentation state alone, the store holds sign-in state
- `ProviderClient` implements switch, renew, sign-out, and active store reads once, over stores, locks, and usage each provider states
- Sign-in takes no pasted code: Claude Code, `codex app-server`, `agy`, and `gcloud` each catch their browser callback on a loopback port
- Sign-ins write a fresh private store outside any turn, then one turn registers a new account or renews the account with the same identity
- Temporary stores of refused, canceled, and renewing sign-ins are deleted, and a wrong account leaves every saved login alone
- New accounts switch in only when their provider has no active account
- Credential-store mutations serialize by provider on one FIFO turn queue, with independent providers running concurrently
- Switches, removals, and finished sign-ins cancel their provider's running usage reads before taking a turn and start them again after it
- Usage reads run outside their provider's turn, so a switch never waits for a canceled read, and a removal waits for its own account's read
- Active accounts follow each provider's active store, and a switch selects its account once the store holds the login
- Switches first read the incoming account's usage from its private store, and a read marking it for sign-in stops the switch before any store changes
- Switches and sign-ins write the active store while the provider's desktop app and daemon are stopped, then start both again
- Desktop apps closed before a switch stay closed
- Desktop apps reopen with their restored state, and an app refusing to quit stops the write and shows as a failure on its card
- Apps that were behind other windows and take the foreground while reopening hand it back to the app in front
- Switches started during a relaunch cancel it, so the canceled switch reopens the app it closed and the last switch closes it again
- Account identity is account id with organization id, every identity check compares both
- Failures needing a new sign-in mark the account for sign-in and its reading stale, every other failure logs and leaves its card connected
- Accounts marked for sign-in read no usage until their own store holds a matching login that has not expired
- Four causes alone mark an account for sign-in: no login, a login its tool ended, a past end date, or another account in an inactive store
- Active store reads mark an account named beside an ended login, and a new login in that store starts a usage read to clear its mark
- Active stores holding another account move the active account and mark none
- Failed active store reads keep the active account and hold their provider's usage reads, as its private store would read as signed out
- Outside sign-ins replace the active login, and Relay saves the login of its last active store read into the outgoing private store
- Accounts an outside change moves out of the active store read usage at once, as a sign-out ends their saved login too
- Outgoing private stores keep a login renewed later than the one Relay last read
- Launches under a moved accounts directory rename Claude Keychain items before any read and record the directory in `accounts.json` after all succeed
- Opening the menu reads accounts due on the 3-minute schedule. Inactive accounts follow the menu schedule after it closes
- Each account keeps its earliest current window reset after its last attempt
- Missed resets are due when the account can read again, even after a failed active store read
- Relay retries a timeout, a reply without rate limits or a Codex internal error after 3 minutes. A second consecutive failure moves retries to the 30-minute interval. An earlier window reset can bring the next retry forward after the 3-minute rest
- Scheduled reads run while a display is awake and the network is reachable, and one read of due accounts follows once both hold again
- Relay queues stale readings first in each batch, reads up to 2 accounts at a time and stops each saved account's `codex app-server` after its read
- Store watches compare the login before taking a turn and skip Relay's own file writes
- Saves write `accounts.json` once after a group of usage reads, and only when its content changed
- Refresh checks run on menu open and every 3 minutes while visible, then every 5 minutes within 15 minutes of opening
- Hidden menu checks run every 15 minutes until an hour after opening, then every 30 minutes, with earlier checks at scheduled resets
- Low Power Mode, Low Data Mode, expensive networks and a hot Mac (`thermalState` serious or critical) keep hidden menu checks at 30 minutes
- One loop waits for the next read or the next sign-in to end, and each turn listens on a wake of its own, so no request is lost between turns
- `flatMapLatest` of `AsyncAlgorithms` 1.1.7 stays out, as it traps, hangs and ignores a sooner wait asked for behind a busy reader
- Quitting cancels every account operation and provider read, waits five seconds at most for them and then for each provider to close, and saves the accounts
- Requests canceled by their caller return at once, and the provider read they started ends before the next one takes its turn
- Log metadata marks account ids public and emails and paths private, errors pass as `error:`, failures hold no token
- `accounts.json` loads at launch, so the menu shows saved readings before the login shell answers
- Failed `accounts.json` loads start no trigger and leave the file unwritten

## [02]-[CLAUDE]

Claude stores are Claude Code config directories, each with an account file and a login Keychain item:
- Active account uses the active store Claude Code resolves, every other account a private config directory under `Accounts/<id>/Claude`
- Relay sends no request to Anthropic, and a store's login reads from its Keychain item and account file
- Keychain item names end in 8 hex digits of the store directory path's SHA-256, so a login's address includes that path
- Claude Code reports no login when its 2-second Keychain read times out, so `claude auth status` decides no sign-in state
- Logins end at the item's `refreshTokenExpiresAt`, which neither a refresh nor a sign-in from a refresh token moves later
- `get_usage` control requests on standard input of `claude -p --input-format stream-json` report a store's usage
- `skip_behaviors` in a request leaves out the transcript scan of `/usage`, which reads every session of the last 7 days
- Claude Code alone refreshes tokens, since refresh tokens are single use and a second refresher revokes the token family
- Usage requests start no Remote Control bridge, so a read creates no claude.ai session
- Usage reads serialize across Claude stores, running one `claude` at a time
- Claude Code reads its login again under its refresh lock, so a login moved under that lock ends a running read and revokes nothing
- Claude Code refreshes a token within 5 minutes of expiry and waits 2 seconds for a refresh in progress at `SIGTERM`
- Usage reads starting on a token expiring within 10 minutes run under a 180-second limit, every other read under 60 seconds
- Cancel and quit signal a running usage read only while its token expires over 10 minutes out, and a canceled queued read starts no `claude`
- `limits` rows are the usage endpoint reply or Claude Code's snapshot under 60 seconds old, and a reply without `limits` means the fetch failed
- When Claude Code fills a missing account entry during a usage read, Relay uses that same report after matching the account and organization
- Switches read their stores once under lock, and run usage once and retry only for a store missing its account entry
- Reads finding no login or a blanked one beside an account entry repeat under Claude Code's locks before they count
- Keychain items trust `/usr/bin/security` alone, reads and writes go through the `security` CLI, never Security framework calls
- `security find-generic-password -w` prints an item holding a non-ASCII or control byte as hex, which Relay decodes before reading or moving it
- Security framework writes stamp the item's partition list with Relay's signature, and every later `claude` and Claude Desktop read prompts
- Writes pass `security -i` lines up to 4032 bytes, Claude Code's limit, and longer items as `add-generic-password -X` arguments
- Writes to an item or account file replace Relay's fields and keep the rest (`mcpOAuth` MCP server logins)
- Claude Code can seal item sections into `-overflow-a` and `-overflow-b` items, which Relay moves and deletes with their item
- Switches delete overflow items only where `keychainOverflow` in an item names them, removals always delete them
- Stores with a login sealed in an overflow item fail their read, never reading as signed out
- Claude Code signs out by revoking the refresh token and deleting the item, and ends a refused login by blanking the item's tokens
- `claude` children point at one store and drop variables that redirect their credential or API
- Claude Code refreshes under `.oauth_refresh.lock` and `<realpath>.lock` and writes credentials under `.storage-write.lock` in its store
- Relay watches release of `.storage-write.lock` to re-read Claude's active account
- Claude Code writes `.credentials.json` when a Keychain write fails and reads it only while the item is absent
- While `.credentials.json` exists, running sessions detect outside writes by its mtime alone, Relay's Keychain writes delete it
- Switch holds Claude Code's locks on every store it touches and runs no `claude` child inside
- Switches save the outgoing login before they write the active store, and no cancel stops a switch between both writes
- Private copies holding the active store's token are leftovers of a switch, deleted after each switch and at launch
- Account entries of a leftover copy replace an active entry naming another account before the copy is deleted

## [03]-[CODEX]

Relay drives `codex app-server` over JSON lines on stdio, one server per `CODEX_HOME`:
- `codex` resolves from the login shell's `PATH`, then from the Codex desktop app's bundled `codex-cli`
- Active account uses the active `CODEX_HOME`, every other account a private home under `Accounts/<id>/Codex`
- Switches require `config/read` to report `cli_auth_credentials_store` unset or `file` and `forced_chatgpt_workspace_id` unset
- In both modes, `auth.json` holds the login regardless of the desktop app's `secret_auth_storage` flag
- Switches hold Codex's exclusive locks, `auth.lock` then `auth.json.lock`, as a sign-in or sign-out commits under the second alone
- Switches save the active `auth.json` into the outgoing home, then write the incoming file byte for byte
- Codex refreshes tokens by compare-and-swap on `auth.json`, so a running session keeps its account and never overwrites a switch
- Codex refreshes outside file locks within 5 minutes of access token expiry, or 8 days after its last refresh for tokens without an expiry
- Codex rereads `auth.json` and skips refresh for another account. Only a refresh begun before the write spends a saved refresh token
- Codex clients are user-owned `codex` processes with `CODEX_HOME` or `$HOME/.codex` resolving to the active home
- Clients include `codex app-server` children of Skydive and IDE extensions
- SkydiveHelper and the ChatGPT for Chrome extension host open no Codex store, as each reaches Codex over a socket
- Switches saving a login due for refresh refuse while a Codex client runs, naming each pid and terminal, and never signal a client
- Running sessions keep their account until they restart: CLI sessions on their next start, IDE extensions on a window reload
- Shared `codex app-server` daemons stop and start around a write only while `daemon version` answers, since `start` starts an absent one
- Daemons restart with `featureOverrides` from `app-server-daemon/settings.json` because `start` replaces saved overrides
- Terminal `codex` sessions use the shared daemon by default. Relay refuses a switch and names both when a daemon and terminal client run together
- After a write, `account/read` on the active home must name the incoming account, else the switch fails on its card
- `codex login` and a sign-out revoke the login their home holds at OpenAI, ending every saved copy, so accounts are added and renewed through Relay
- Usage reads refused with an internal error ask `account/read` to refresh, and no account beside `requiresOpenaiAuth` marks the login as ended
- Servers restart when their home's `auth.json` or the `codex` executable changes, as a running server keeps the login and build it started with
- Sign-in runs in a fresh home, subscribes before `account/login/start`, and cancels a pending login by its returned `loginId`
- Usage reads prefer weekly limits:
  - Partial responses keep omitted meters as previous readings for the same user and workspace
  - Responses missing every window leave the whole reading stale
- Each quota retains its reported duration, and each bucket shows one meter: its most restrictive current window
- Quotas from a different workspace leave existing meters stale and never mark the login invalid
- Lines read with no length limit, since a `config/read` reply holds the whole effective configuration and outgrows the 128 KiB Subprocess default

## [04]-[ANTIGRAVITY]

Relay drives `agy` through one-shot commands, each inactive account under its own `HOME`:
- Active login reads from the `gemini` / `antigravity` Keychain item, then from `~/.gemini/antigravity-cli/antigravity-oauth-token`
- `agy` and the Antigravity desktop app prefer the Keychain item, and a token refresh writes both, so a switch writes both
- Every account keeps its login in `Accounts/<id>/Antigravity`, a home with the same folders as the user's own
- `agy` takes its data directory from `HOME` alone, `AGY_CLI_FORCE_FILE_TOKEN_STORAGE=1` keeps it off the Keychain
- Sign-in runs `agy acp` in a fresh home, and ACP `authenticate` with `oauth-personal` opens Google sign-in and receives its callback
- `agy acp --login` waits for a pasted code from a terminal without a browser, so Relay never runs it
- `agy usage --json` in the account's home reports both model groups, the email comes from the login file, and no plan is reported
- Usage reads of the active account first copy its login into the account's home
- `agy usage` exits 1 with one message both offline and signed out, so `invalid_grant` in `cli.log` alone marks a login as ended
- `disabled` buckets show no meter, and an epoch reset timestamp means no reset is scheduled
- Each model group shows one meter: its weekly window, or its five-hour window while that one is exhausted
- Antigravity's desktop app rewrites the shared login while it runs, so the switch reads and writes it only after the app quits
- Removing the active account runs `agy logout`, and an inactive account's removal deletes its home alone
- Relay sends no request to Google and calls no Antigravity endpoint

## [05]-[COLAB]

Relay drives `colab` through one-shot commands using standard Google ADC files:
- Active login reads and writes `$XDG_STATE_HOME/colab/adc.json` (`~/.local/state/colab/adc.json`)
- Every inactive account keeps its ADC file at `Accounts/<id>/Colab/adc.json`
- Sign-in runs `gcloud auth application-default login` with scope `colaboratory` in a temporary `CLOUDSDK_CONFIG` directory
- Relay copies the ADC file into account storage and sets `GOOGLE_APPLICATION_CREDENTIALS` to its path for usage reads
- `colab --auth adc usage` reports remaining compute units, hourly burn rate and active assignment count
- `invalid_grant` or `RefreshError` on standard error marks the login as ended
- Removing the active account deletes the active ADC file without revoking shared Google Cloud grants
- Relay sends no request to Google and calls no Colab endpoint directly

## [06]-[PROCESSES]

Relay spawns one login shell at launch and drives each provider through its native tools:
- Every child except `codex app-server` runs under a timeout, the server puts one on each request
- Later children and file locations take the login shell's exports in place of the launch environment
- Failed login shell reads stop launch and show in the menu bar extra
- Launch registers Relay as a login item while `SMAppService` reports it unregistered and defaults key `login.open` is on
- Open at Login in the menus registers and unregisters it and sets that key
- Items waiting for approval show as Allow Relay to Open at Login, which opens Login Items in System Settings and keeps the key on

## [07]-[INTERFACE]

Menu bar extra uses a `StatusItemSession` popover (`NSStatusItemExpandedInterfaceDelegate`) with `WindowRoot` and a fitted native `ScrollView` (`.safeAreaBar`, `.scrollEdgeEffectStyle(.soft)`, concentric scroll indicators):
- Clicks and accessibility presses on the status item open the menu and close it again
- Dragging the menu pins it open through focus changes and outside clicks until Escape or the status item closes it
- Hidden menus lay out at launch and after each account change, so opening shows a finished window
- Provider tabs (`TabRow`) list one provider's accounts at a time, and defaults key `provider` holds the selected tab
- Tab switches keep the tab row and footer in place, replace the cards, and return the scroll position to the top
- Cards name their provider and plan after the email and tint the active provider glyph with the system accent
- Providers without an account show an empty state with Add Account
- Menu and widget meters use the system accent below 90%, yellow from 90% and red at 100%, with lighter tints in dark mode
- Active accounts show a status dot at the threshold in `usage.alert` (0.95)
- Tool tip and accessibility value of the status item name the active account with the highest current use, or what needs attention
- Check All Usage Now (Command-R) and a pull on the cards read usage whatever its age
- A failed usage read marks the previous reading stale immediately. Only a successful read makes usage current again
- Stale readings stay dim after relaunch and show the age of the last successful read
- After a failed check, the card shows the cause and any scheduled retry time, then shows progress during the next check
- Current windows past their reset display Reset and an empty meter. Previous readings keep their last value and never block a current window
- Past sign-in expiry shows as the card note, a future one as the card date
- Cards marked for sign-in state the cause: no login, a login the tool ended, or another account
- Cards marked for sign-in or past sign-in expiry swap the provider glyph for an account symbol that starts browser sign-in
- Add Account in the footer starts sign-in for the selected provider in one click, available whenever no sign-in runs
- Sign-in progress, refusal, or confirmation shows beside Add Account
- Failed switches stay on their card until the menu closes or a later switch succeeds
- Confirmations name the account added and disappear when dismissed or when the menu closes
- Sign-ins that end while the menu is closed post a notification, which leaves once the menu opens
- Exhausted windows schedule a notification for their reset, delivered by macOS whether Relay runs or not
- Readings that lift a block take its scheduled notification away, and a delivered one stays until the menu opens
- Refused deliveries are tried again at the next refresh check, menu opening or changed notice
- Notices of a sign-in leave once another starts, and never return after the menu opened
- Silent notifications name the provider and window, never an address. Inactive accounts offer Switch to This Account
- Clicks on a notification open the menu at its provider
- Usage widget and Control Center control read `usage.json` in Relay's app group, and their extension reads no provider and no login
- After each batch of reads, Relay writes changed widget data with an entry for now and one per future reset or sign-in expiry
- Widgets name services and plans, never an address, and keep their last reading while Relay is closed
- Control shows the highest use of the active accounts, and a click opens the menu through App Intent Show Usage
- App intents Switch Account and Check Usage act on the same store, and Spotlight and Siri offer both by account name
- Account removal asks in a confirmation from `OverlayCanvas`, which asks again when the account becomes active or inactive meanwhile and closes when the account cannot be removed
- Connected cards offer Sign In Again alongside the active account or switch command. Disconnected cards offer Sign In
- Renewing the same account and organization clears the previous login's failures and expiry and starts a fresh usage read
- Card menus also offer Check Usage Now, Move Up, Move Down, Remove Account, then status item commands
- Move Up, Move Down, and drags reorder a card among its provider's accounts
- Status item context menu holds Add Account, Check All Usage Now, Open at Login and Quit Relay

## [08]-[TELEMETRY]

Relay logs through swift-log to `~/Library/Logs/app.rasm.relay/Relay.log`, or `<output.dir>/relay/logs/Relay.log`, one logger label per owning type:
- File records are OpenTelemetry log records as JSON lines, `info` and above for `Relay` scopes and `warn` and above for every other scope
- Files rotate to `.1` through `.7` at 8 MiB or 45 days, and a rotated file older than 45 days is deleted, as a login lasts 30
- Launch logs each Claude account's store by Keychain service, login state, token expiry, and login end, and each login moved from another directory
- `account marked for sign-in` and `account connected` state each sign-in change with its cause
- Records hold every value whole in a file readable by its owner alone, and OTLP log export writes `<private>` for each value not marked public
- Failed account operations log one error per account, operation, and cause, and `account failure cleared` states repeats once a usage read succeeds
- First failures of a timeout, a reply without rate limits, or a Codex internal error log at `info`, and a second in a row logs the error
- Sign-in failures log as `account marked for sign-in` alone, once per change
- Account operations run in a span and an Instruments signpost interval named by the operation, which MetricKit counts and times by the day
- Main thread stalls over half a second log their stack when the limit passes and their whole length once the thread answers
- MetricKit crash, hang, CPU exception, disk write, and launch reports log their measures, pid, version, build of macOS, and the operations that ran
- Daily MetricKit reports log those fields and the whole report under `report`
- Crash reports of `app.rasm.relay` written since the last launch log one `FATAL` record each at launch
- `codex app-server` standard error logs at `debug` under `Relay.CodexClient`, drained after the connection ends to keep a failing server's last lines
- Account state sits in `Application Support/app.rasm.relay`, named by the bundle identifier
- Defaults keys `log.level`, `log.filter`, `log.target`, `output.dir`, `log.size`, `log.age`, `log.backups`, `state.dir`, `login.open` and `usage.alert` set each value
- `defaults write app.rasm.relay <key> <value>` sets a key, or environment variable `RELAY_<KEY>` (`RELAY_LOG_LEVEL`) sets it
- `log.size`, `log.age`, and `log.backups` values take `-int`, and `log.filter` values take `-array`
- `log.level` and `log.filter` apply while Relay runs
- `OTEL_EXPORTER_OTLP_ENDPOINT` in defaults or environment enables OTLP export for each signal except those with `OTEL_<SIGNAL>_EXPORTER=none`
- Environment variables override defaults for all `OTEL_*` keys swift-otel reads, including headers, protocol, sampler and batch settings
- Quitting cancels and awaits account tasks and shuts down Codex with a 5-second timeout, saves accounts, and gracefully shuts down telemetry services
