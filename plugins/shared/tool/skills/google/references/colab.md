# [COLAB]

Run a model from the project through Pi or T3. For a Python kernel, use Google's Colab MCP server. Both consume units from assignment through setup and idle time.

## [01]-[MODELS]

Select Colab in T3, or run `pi-colab` from the project directory. The build is abliterated.

| [INDEX] | [MODEL]                  | [ID]                       | [GPU] |
| :-----: | :----------------------- | :------------------------- | :---- |
|  [01]   | DeepSeek V4.1 Flash 1214 | `deepseek-v4.1-flash-1214` | G4    |

- `pi-colab` requests a runtime on the first inference. A new runtime downloads 294 GiB, so its first reply takes about 25 minutes. Later short replies take about 25 seconds
- `google <account> pi-colab` selects the payer. Otherwise the service prefers an account that holds a G4, then the account active in Relay, then one with no assignment, then the largest balance
- Pi sessions share one lease from `google serve`. With no G4 to reuse, it asks each funded account in turn, in four rounds 15 seconds apart
- Pi runs project tools on its host and passes prompts, attachments and tool output over SSH to llama.cpp on the runtime
- The service releases a runtime after 60 idle minutes. Closing Pi keeps it. A service restart leaves it billing with no idle timer until the next message reuses it
- `GET http://127.0.0.1:7493/` lists live leases with their account and model. Release one with `DELETE http://127.0.0.1:7493/colab/leases/<id>?release=true` on the same host. Without a lease, use `<account>_delete_runtime`. `colab stop` returns 404 for these runtimes
- `google <account> colab usage --json` gives the balance, hourly rate and assignment count. Look for an orphaned `pi-*` runtime before allocating

## [02]-[KERNELS]

Use `https://colaboratory.googleapis.com/mcp` through the `colab` server. Prefix every tool below with the selected `<account>_`.

1. Read `list_runtimes` and `list_sessions`. Reuse a compatible runtime and a session you opened. A new session isolates variables and shares files
2. For a new runtime, read `list_runtime_specs` and pass an eligible spec as `runtime.runtimeSpec` to `create_runtime` with a fresh UUIDv4 `requestId`
3. Pass the runtime name to `create_session`. Keep its full `runtimes/…/sessions/…` name for every call in this kernel
4. Send `execute_code` the `session`, code and a fresh UUID `executionId`. A `runtime` target alone opens another kernel
5. Read `executionError` and `outputTruncated`. Calls in one session queue, so independent work can use separate sessions
6. Save durable outputs, then `delete_session` for each kernel you opened. The runtime continues to bill until released

### [02.1]-[INTERRUPTIONS]

- Creation timeout → repeat the identical request and ID. A fresh ID can allocate a second machine
- Execution timeout or unavailable service → repeat the identical session, code and execution ID to reattach
- Reusing an execution ID after a returned result runs the code again
- `FAILED_PRECONDITION` → read the reason. Reuse a machine, choose another eligible shape on the same account, or return later
- `RESOURCE_EXHAUSTED` → back off on the same account. Cancellation interrupts the session's current code, even when another caller started it

### [02.2]-[FILES_AND_RELEASE]

- `get_runtime` returns `connectionInfo`. Send its token as `X-Colab-Runtime-Proxy-Token` to its URL. Refresh with `get_runtime` at expiry
- Use paths relative to the runtime root. `GET /files/content/out.csv` downloads `/content/out.csv` directly
- `PUT /api/contents/content/in.csv` takes `{"type":"file","format":"text","content":"…"}`. Use base64 for binary files and chunks under 50 MB
- For a job with release requested, download results before `delete_runtime`. It erases every session and file. Leave shared runtimes running
- When release is uncertain, use `list_runtimes` under the payer. A closed terminal or browser tab can leave a machine assigned

## [03]-[RUNTIME_API]

Use the [Colab API](https://developers.google.com/colab/api) for programmatic allocation. The CLI's `new` still uses a tunnel endpoint that can time out on premium GPUs.

- Accept Colab's terms and enable `colaboratory.googleapis.com` in the quota project. The OAuth grant needs the `colaboratory` scope
- Send `POST https://colaboratory.googleapis.com/v1beta/runtimes?requestId=<uuid4>` with `{"runtimeSpec": …}` from the eligible specs
- Keep the returned operation name and wait for `done`. Read `error.details[].reason` on refusal and `response.name` on success
- `google <account> colab` selects the CLI session store and ADC for usage, SSH and CLI transfers. A hosted MCP session has its own resource name
- In the browser, save results and interrupt the cell. Confirm release under Manage sessions

### [03.1]-[SITE_GRANTS]

Colab site is granted machines the API is refused. On December 16, 2026 the API refused an A100 five times with `NO_RUNTIMES`. The site was granted an A100 in 26 seconds on the same account, minutes after one refusal. Neither was granted a G4 or H100 that week.

- When the API refuses a G4, run `google <account> open colab`, select a G4 with standard memory under Runtime → Change runtime type and press Connect. Send the message again
- Runtimes connected on the site appear in the API with their `connectionInfo`. The service serves from one and releases it after the idle window
