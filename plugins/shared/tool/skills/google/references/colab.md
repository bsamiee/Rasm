# [COLAB]

On a Forge Mac, `gslot colab [slot]` opens the shared notebook in the chosen browser account. For Mac files, run `gslot colab [slot] --pi` from the project. Both routes use one Qwen4 35B A3B model. Choose one route per session. Pi executes tools locally and sends prompts and tool outputs to the runtime.

The launcher's preflight reads Pi's provider file, checks the local port, reserves one launch and requires a positive balance and an idle account. It prints the assignment name. Quit Pi to request release, then inspect `gslot exec <slot> -- colab sessions` after an interruption. Stop only the remaining named job. The model's idle timer can end a session while a tool is running. Save local work as it proceeds.

## [01]-[AUTH]

Default `--auth=oauth2` shares one macOS Keychain slot regardless of `HOME`, so Forge's `colab` wrapper keeps ADC and session files per slot under `${XDG_STATE_HOME:-$HOME/.local/state}/colab/<slot>/`:
- `gslot colab-init <slot>` mints slot ADC in a throwaway `CLOUDSDK_CONFIG`, checks its account with `colab whoami`, and sets its quota project
- Default `~/.config/gcloud/application_default_credentials.json` stays untouched for Cloud SDK and Pulumi
- Each account requires Colab Terms of Service acceptance once in Chrome and `colaboratory.googleapis.com` enabled on its quota project
- `GOOGLE_SLOT=<slot> colab` and `gslot exec <slot> -- colab` add `--auth=adc`, slot `--config`, and `-i ~/.config/ssh/id_ed25519.pub` on `ssh`
- Wrapper defaults set zero assign retries and a 90 s request timeout, and explicit flags override each
- Keep the assigned name with the job. Inspect `colab usage` for the owner. A 412 concurrency or 503 capacity response stops allocation. [Colab usage rules](https://research.google.com/colaboratory/faq.html)
- Pass `--public-api` (`COLAB_CLI_PUBLIC_API=1`) to target `colaboratory.googleapis.com` when using the public API surface

## [02]-[HARDWARE]

Read the assigned GPU, free memory and CU per hour in the runtime. GPU eligibility describes what can be requested. The actual device and available system memory determine how much of this model fits. An L4 has already run the model with partial offload. A GPU name alone cannot establish throughput.

Use Apple silicon for desktop work and Metal. Use a Colab assignment for a bounded CUDA job such as a public transcription or an interactive model. For rendering, compare device support, scene memory and a representative completed frame including setup. Keep a persistent queue on a machine that can finish the work unattended.

## [03]-[EXECUTION]

For a separate compute task, inspect `colab help <command>` for installed transfer and timeout options.
- Transfer the selected inputs with `colab upload` or regional Cloud Storage. Retrieve durable checkpoints before disconnecting.
- Prepend binary folders to `LD_LIBRARY_PATH` (`/content/bin:/usr/lib64-nvidia:${LD_LIBRARY_PATH:-}`) so `/usr/lib64-nvidia` CUDA libs stay visible
- Match prebuilt CUDA binaries and `cudart` libraries to the driver version `nvidia-smi` reports
- `colab exec` aborts after 30s of stdout silence by default; pass `--timeout <seconds>` (or `0`) and flush a periodic heartbeat from long scripts
- Use a dedicated assignment for disposable jobs. Stop the named session after retrieving results. In the browser, disconnect and delete the runtime after saving the notebook.

## [04]-[TUNNELS]

The Forge Pi launcher starts the official Colab SSH proxy with an ephemeral assignment, forwards the model on loopback and starts Pi only when the model reports ready. The provider entry in Pi alone allocates nothing. No public endpoint is needed. Keep private client material on an approved processing route.

For other tasks, use the official [Colab CLI](https://github.com/googlecolab/google-colab-cli) for the supported lifetime of the assignment. Read `colab help ssh` before configuring a different client.
