# [RELAY]

Relay shows Claude, OpenAI, and Antigravity subscription usage and switches accounts in the menu bar.

## [01]-[STATE]

One store owns every trigger and account state change, views call it and provider clients return results to it:
- Views hold presentation state alone, the store holds sign-in state
- `ProviderClient` holds every provider operation, so add, switch, renew, remove, and usage take one path in the store for all providers
- Sign-in takes no pasted code: Claude Code, `codex app-server`, and `agy` each catch their browser callback on a loopback port
- Sign-ins write a fresh private store outside any turn, then one turn registers a new account or renews the account with the same identity
- Temporary stores of refused, canceled, and renewing sign-ins are deleted, and a wrong account leaves every saved login alone
- New accounts switch in only when their provider has no active account
- Credential-store mutations serialize by provider on one FIFO turn queue, with independent providers running concurrently
- Switches, removals, and finished sign-ins cancel their provider's running usage reads before taking a turn and start them again after it
- Usage reads run outside their provider's turn, so a switch never waits for a canceled read, and a removal waits for its own account's read
- Active accounts follow each provider's active store, and a switch selects its account once the store holds the login
- Switches quit and reopen the provider's running desktop app after the store changed, and leave a closed app closed
- Desktop apps reopen with their restored state, and an app refusing to quit shows as a failure on its card
- Apps that were behind other windows and take the foreground while reopening hand it back to the app in front
- Switches started during a relaunch cancel it and relaunch once for the last account
- Account identity is account id with organization id, every identity check compares both
- Failures needing a new sign-in mark the account for sign-in and its reading stale, every other failure logs and leaves its card connected
- Accounts marked for sign-in read no usage until their own store holds a matching login that has not expired
- Store reads alone mark an account for sign-in: no login, a login its tool ended, a past end date, or another account in an inactive store
- Active stores holding another account move the active account and mark none
- Launches under a moved accounts directory rename Claude Keychain items before any read and record the directory in `accounts.json` after all succeed
- Usage reads are spaced 3 minutes for an active account and 30 minutes for an inactive account, or until its next window reset
- Refresh checks run on menu open and every 3 minutes while visible, then every 5 minutes within 15 minutes of opening
- Hidden menu checks run every 15 minutes until an hour after opening, then every 30 minutes, with earlier checks at scheduled resets
- Log metadata marks account ids public and emails and paths private, errors pass as `error:`, failures hold no token
- Pending and failed `accounts.json` loads start no trigger, a failed load leaves the file unwritten

## [02]-[CLAUDE]

Claude stores are Claude Code config directories, each with an account file and a login Keychain item:
- Active account uses the active store Claude Code resolves, every other account a private config directory under `Accounts/<id>/Claude`
- Relay sends no request to Anthropic, and a store's login reads from its Keychain item and account file
- Keychain item names end in 8 hex digits of the store directory path's SHA-256, so a login's address includes that path
- Claude Code reports no login when its 2-second Keychain read times out, so `claude auth status` decides no sign-in state
- Logins end at the item's `refreshTokenExpiresAt`, which neither a refresh nor a sign-in from a refresh token moves later
- `claude -p "/usage" --safe-mode --output-format stream-json --verbose --no-session-persistence` reports a store's usage
- Claude Code alone refreshes tokens, since refresh tokens are single use and a second refresher revokes the token family
- Print-mode `/usage` starts no Remote Control bridge, so a read creates no claude.ai session
- Usage reads serialize across Claude stores, running one `claude` at a time
- Claude Code reads its login again under its refresh lock, so a login moved under that lock ends a running read and revokes nothing
- Claude Code refreshes a token within 5 minutes of expiry and waits 2 seconds for a refresh in progress at `SIGTERM`
- Usage reads starting on a token expiring within 10 minutes run under a 180-second limit, every other read under 60 seconds
- Cancel and quit signal a running usage read only while its token expires over 10 minutes out, and a canceled queued read starts no `claude`
- `/usage` rows are the usage endpoint reply or Claude Code's snapshot under 60 seconds old, and null while the fetch fails
- Print-mode runs fill a missing account entry from Claude Code's profile fetch
- Switches read their stores once under lock, and run usage first only for a store missing its account entry
- Keychain items trust `/usr/bin/security` alone, reads and writes go through the `security` CLI, never Security framework calls
- `security find-generic-password -w` prints an item holding a non-ASCII or control byte as hex, which Relay decodes before reading or moving it
- Security framework writes stamp the item's partition list with Relay's signature, and every later `claude` and Claude Desktop read prompts
- Writes pass `security -i` lines up to 4032 bytes, Claude Code's limit, and longer items as `add-generic-password -X` arguments
- Writes to an item or account file replace Relay's fields and keep the rest (`mcpOAuth` MCP server logins)
- Claude Code can seal item sections into `-overflow-a` and `-overflow-b` items, which Relay moves and deletes with their item
- Stores with a login sealed in an overflow item fail their read, never reading as signed out
- Claude Code signs out by revoking the refresh token and deleting the item, and ends a refused login by blanking the item's tokens
- `claude` children point at one store and drop variables that redirect their credential or API
- Claude Code refreshes under `.oauth_refresh.lock` and `<realpath>.lock` and writes credentials under `.storage-write.lock` in its store
- Relay watches release of `.storage-write.lock` to re-read Claude's active account
- Claude Code writes `.credentials.json` when a Keychain write fails and reads it only while the item is absent
- While `.credentials.json` exists, running sessions detect outside writes by its mtime alone, Relay's Keychain writes delete it
- Switch holds Claude Code's locks on every store it touches and runs no `claude` child inside
- Switch records its target after reading every store it moves, a failed move and launch finish a recorded switch
- Outside sign-ins replace the active credential, Relay saves the credential of its last active store read into the outgoing private store
- Outgoing private stores keep a credential expiring later than the one Relay last read

## [03]-[CODEX]

Relay drives `codex app-server` over JSON lines on stdio, one server per `CODEX_HOME`:
- `codex` resolves from the login shell's `PATH`, then from the Codex desktop app's bundled `codex-cli`
- Active account uses the active `CODEX_HOME`, every other account a private home under `Accounts/<id>/Codex`
- Switch requires `config/read` to report `cli_auth_credentials_store` unset or `file` and `forced_chatgpt_workspace_id` unset
- Switches hold Codex's exclusive lock on `auth.lock`, save the active `auth.json` into the outgoing home, then write the incoming file byte for byte
- Codex refreshes tokens by compare-and-swap on `auth.json`, so a running session keeps its account and never overwrites a switch
- Running sessions keep their account until they restart: CLI sessions on their next start, IDE extensions on a window reload
- Shared `codex app-server` daemons restart after a switch only while `daemon version` answers, since `restart` starts an absent one
- `codex login` revokes the login its home holds before it signs in, so a second OpenAI account is added through Relay
- Sign-in runs in a fresh home, subscribes before `account/login/start`, and cancels a pending login by its returned `loginId`
- Usage reads prefer weekly limits:
  - Partial responses keep omitted meters as previous readings for the same user and workspace
  - Responses missing every window leave the whole reading stale
- Each quota retains its reported duration. An exhausted shorter window stays visible beside a longer window in its bucket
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
- Each model group shows its weekly window, and its five-hour window only while exhausted
- Antigravity's desktop app rewrites the shared login while it runs, so a switch writes the login again between its quit and reopen
- Removing the active account runs `agy logout`, and an inactive account's removal deletes its home alone
- Relay sends no request to Google and calls no Antigravity endpoint

## [05]-[PROCESSES]

Relay spawns one login shell at launch and drives each provider through its native tools:
- Every child except `codex app-server` runs under a timeout, the server puts one on each request
- Later children and file locations take the login shell's exports in place of the launch environment
- Failed login shell reads stop launch and show in the menu bar extra
- Launch registers Relay as a login item while `SMAppService` reports it unregistered, so a login item turned off stays off

## [06]-[INTERFACE]

Menu bar extra uses a `StatusItemSession` popover (`NSStatusItemExpandedInterfaceDelegate`) with `WindowRoot` and a fitted native `ScrollView` (`.safeAreaBar`, `.scrollEdgeEffectStyle(.soft)`, concentric scroll indicators):
- Cards name their provider after the email, as one email can hold a Claude and an OpenAI account
- Gauges dim after a failed usage read. A stored reading loads as current unless the account requires sign-in
- Current windows past their reset display Reset and an empty meter. Previous readings keep their last value and never block a current window
- Past sign-in expiry shows as the card note, a future one as the card date
- Cards marked for sign-in state the cause: no login, a login the tool ended, or another account
- Cards marked for sign-in or past sign-in expiry swap the provider glyph for an account symbol that starts browser sign-in
- Populated menus keep Add Account in the footer, available whenever no sign-in runs
- Sign-in progress, refusal, or confirmation shows beside Add Account
- Failed switches stay on their card until the menu closes or a later switch succeeds
- Confirmations name the account added and disappear when dismissed or when the menu closes
- Account removal uses a confirmation from `OverlayCanvas` and checks that removal is still available after confirmation
- Card context menus place Move Up and Move Down above a divider, Remove Account above the next divider, then Add Account, a divider, and Quit Relay
- Status item context menu contains Add Account and a divider when Relay has a store, followed by Quit Relay

## [07]-[TELEMETRY]

Relay logs through swift-log to `~/Library/Logs/app.rasm.relay/Relay.log`, or `<output.dir>/relay/logs/Relay.log`, one logger label per owning type:
- File records are OpenTelemetry log records as JSON lines, `info` and above for `Relay` scopes and `warn` and above for every other scope
- Files rotate to `.1` through `.7` at 8 MiB or 45 days, and a rotated file older than 45 days is deleted, as a login lasts 30
- Launch logs each Claude account's store by Keychain service, login state, token expiry, and login end, and each login moved from another directory
- `account marked for sign-in` and `account connected` state each sign-in change with its cause
- Records hold every value whole in a file readable by its owner alone, and OTLP log export writes `<private>` for each value not marked public
- Failed account operations log once per account, operation, and cause, and `account failure cleared` states repeats once a usage read succeeds
- Account operations run in a span and an Instruments signpost interval named by the operation
- MetricKit hang, CPU exception, disk write, and launch reports log pid, bundle id, and version
- Daily MetricKit reports log those fields and the whole report under `report`
- Crash reports of `app.rasm.relay` written since the last launch log one `FATAL` record each at launch
- `codex app-server` standard error logs at `debug` under `Relay.CodexClient`, drained after the connection ends to keep a failing server's last lines
- Account state sits in `Application Support/app.rasm.relay`, named by the bundle identifier
- Defaults keys `log.level`, `log.filter`, `log.target`, `output.dir`, `log.size`, `log.age`, `log.backups`, and `state.dir` set each value
- `defaults write app.rasm.relay <key> <value>` sets a key, or environment variable `RELAY_<KEY>` (`RELAY_LOG_LEVEL`) sets it
- `log.size`, `log.age`, and `log.backups` values take `-int`, and `log.filter` values take `-array`
- `log.level` and `log.filter` apply while Relay runs
- `OTEL_LOGS_EXPORTER`, `OTEL_METRICS_EXPORTER`, and `OTEL_TRACES_EXPORTER` in the environment or defaults each start one signal's OTLP export
- Quitting cancels and awaits account tasks and shuts down Codex with a 5-second timeout, saves accounts, and gracefully shuts down telemetry services
