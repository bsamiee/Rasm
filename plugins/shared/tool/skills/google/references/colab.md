# [COLAB]

Run a model from the project through Pi or T3. For a Python kernel, use Google's Colab MCP server. Both consume units from assignment through setup and idle time.

## [01]-[MODELS]

Select Colab in T3 or run `pi-colab` from the project directory.

- Use `/colab` in Pi to pick a payer or `google <account> pi-colab` to pin the process. Automatic selection follows Relay, then looks for an attached GPU, an idle account and the largest balance
- Pi requests compute on the first inference. It reuses a GPU on the chosen account or requests an L4. Only a capacity refusal triggers a T4 High-RAM request on that account
- A fresh VM downloads the selected weights and vision projector on Colab. Use the same host for concurrent sessions to share the lease and loaded model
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

If the API reports no capacity, open a blank notebook on the same account. Choose a GPU under Runtime → Change runtime type, connect and retry the message in Pi. The service can release that VM and its files after the idle window. Save other notebook work before sharing its runtime.
