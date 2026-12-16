# [COLAB]

Run a model from the project through Pi or T3. For a Python kernel, use Google's Colab MCP server. Both consume units from assignment through setup and idle time.

## [01]-[MODELS]

Select **Colab** and a model in T3, or run `pi-colab --model colab/<id>` from the project directory. The four builds are abliterated.

| [INDEX] | [MODEL]                    | [ID]                               | [GPU]                         |
| :-----: | :------------------------- | :--------------------------------- | :---------------------------- |
|  [01]   | DeepSeek V4.1 Flash 1214   | `deepseek-v4.1-flash-1214`          | G4                            |
|  [02]   | DeepSeek V4.1 Flash IQ2    | `deepseek-v4.1-flash-1214-iq2-xxs`  | A100 high-memory              |
|  [03]   | Qwen3.8 Flash Next         | `qwen3.8-flash-next`               | A100 high-memory, then A100   |
|  [04]   | Smaug Qwen4 35B A3B        | `qwen4-35b-a3b`                    | L4, then T4 high-memory       |

- `pi-colab` starts with the first model. It requests a runtime on inference. Use the Pi model picker to change models
- `google <account> pi-colab` selects the payer. Otherwise Pi prefers an account that already holds a fitting machine, then the largest balance
- Each Pi session holds its account on that host. The launcher takes over a fitting machine the account holds, or tries each listed machine once and reports Colab's refusal
- Pi runs project tools on its host and passes prompts, attachments and tool output over SSH to the packaged serving cell
- A stopped turn can keep the GPU for the 15-minute idle window. A model change or session shutdown requests release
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
- Execution timeout or unavailable service → repeat the identical session, code and execution ID to reattach. Reuse after a returned result runs it again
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
- `google <account> open colab` opens the local Drive bookmark when set. The Drive copy runs its own revision on a separate runtime
- In the browser, choose the build for the GPU actually granted, save results and interrupt the cell. Confirm release under Manage sessions

### [03.1]-[SITE_GRANTS]

The Colab site is granted machines the API is refused. On December 16, 2026 the API was granted an L4 in seconds and refused an A100 five times with `NO_RUNTIMES`. The site was granted an A100 in 26 seconds on the same account, three minutes after one refusal. Neither was granted a G4 or H100 that week.

- For an A100 model, run `google <account> open colab`, select A100 under Runtime → Change runtime type and press Connect. Send the message again
- The API lists a runtime connected on the site with its `connectionInfo`, so the launcher serves from it and releases it when the session goes idle
- Qwen3.8 Flash Next generates about 11 tokens a second on a 40 GB A100. Smaug Qwen4 generates about 38 on an L4
