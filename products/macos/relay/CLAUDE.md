# [RELAY]

Relay shows Claude, OpenAI, and Antigravity subscription usage and switches accounts in the menu bar.

## [01]-[STATE]

One store owns every trigger and account state change, views call it and provider clients return results to it:
- Views hold presentation state alone, the store holds sign-in state
- Sign-in takes no pasted code: Claude Code, `codex app-server`, and `agy` each catch their browser callback on a loopback port
- Credential-store mutations serialize by provider on one FIFO turn queue, with independent providers running concurrently
- Active accounts follow each provider's active store, actions re-read them in place of setting them
- Account identity is account id with organization id, every identity check compares both
- Failures needing a new sign-in mark the account for sign-in and its reading stale, every other failure logs and leaves its card connected
- Accounts marked for sign-in read no usage until their own store holds a matching login that has not expired
- Store reads alone mark an account for sign-in: no login, a login its tool ended, a past end date, or another account in an inactive store
- Active stores holding another account move the active account and mark none
- Launches under a moved accounts directory rename Claude Keychain items before any read and record the directory in `accounts.json` after all succeed
- Claude and OpenAI usage reads are spaced 3 minutes for an active account and 30 minutes for an inactive account, or until its next window reset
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
- Claude Code refreshes a token within 5 minutes of expiry and waits 2 seconds for a refresh in progress at `SIGTERM`
- Usage reads starting on a token expiring within 10 minutes run under a 180-second limit, every other read under 60 seconds
- Cancel and quit signal a running usage read only while its token expires over 10 minutes out, and a canceled queued read starts no `claude`
- `/usage` rows are the usage endpoint reply or Claude Code's snapshot under 60 seconds old, and null while the fetch fails
- Print-mode runs fill a missing account entry from Claude Code's profile fetch
- Switches first read usage on a store missing its account entry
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
- Switch refuses to run while the desktop app runs, otherwise stops each affected server and moves `auth.json`
- Sign-in runs in a fresh home, subscribes before `account/login/start`, and cancels a pending login by its returned `loginId`
- Reauthentication installs the result only for the intended user and workspace. A browser wait holds no provider turn
- Usage reads prefer weekly limits:
  - Partial responses keep omitted meters as previous readings for the same user and workspace
  - Responses missing every window leave the whole reading stale
- Each quota retains its reported duration. An exhausted shorter window stays visible beside a longer window in its bucket
- Quotas from a different workspace leave existing meters stale and never mark the login invalid
- Lines read with no length limit, since a `config/read` reply holds the whole effective configuration and outgrows the 128 KiB Subprocess default

## [04]-[ANTIGRAVITY]

Antigravity supplies the email, plan and quota together through the CLI status line:
- Readings of a CLI login Relay does not track register its account, as active stores do for Claude and OpenAI
- First menu opens with tracked Antigravity accounts check the CLI login, and later opens use recent live readings
- Later opens recheck once a reading is due or the last login check is 30 minutes old, at most every 3 minutes
- Sign-in starts `agy acp` with an empty `--gemini-dir` and `AGY_CLI_FORCE_FILE_TOKEN_STORAGE=1`
- ACP `authenticate` with `oauth-personal` opens Google sign-in and lets `agy` receive its callback
- ACP reads use the shared JSON-lines transport without a line length limit
- `agy acp --login` waits for a pasted code from a terminal without a browser, so Relay never runs it
- Sign-in checks the account before replacing the shared login, so a canceled or wrong-account sign-in leaves it alone
- Relay saves the new credential before activating it, so changes from outside Relay cannot discard it
- Switches save the outgoing credential under its Relay account before updating the native `gemini` / `antigravity` Keychain item
- Switches and automatic restoration insert an absent shared item without replacing a login created concurrently
- Relay remembers the account it selects and restores its saved credential when `agy /logout` clears the shared Keychain item
- External sign-ins to another account, or removal of the selected account, end automatic restoration
- Relay leaves running sessions alone; `agy --conversation <id>` reopens a saved local conversation after a switch
- Interactive sessions report their own email and quota through the capture helper and can keep reporting after an account switch
- Changed quota reaches Relay at once, and repeats of the displayed quota advance its observation time at most once a minute per account
- When a native read times out or yields no usable quota, Relay asks the CLI to list sessions in its temporary directory
- ACP's authentication-required response identifies a missing login, and the CLI renews credentials
- Each model group's five-hour and weekly gauges show the percentage used. An epoch reset timestamp means no reset is scheduled
- Remove Account deletes Relay's saved credential, if present, and leaves the native sign-in alone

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
- Populated menus keep Add Account in the footer
- Sign-in progress, cancellation, refusal, or confirmation takes precedence over an Antigravity notice and the add action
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
