# [COLAB]

On a Forge Mac, `gslot colab [slot]` opens the shared notebook in the chosen browser account. For Mac files, run `gslot colab [slot] --pi` from the project. Both routes use one abliterated DeepSeek V4.1 Flash 1214 model. Choose one route per session. Pi executes tools locally and sends prompts and tool outputs to the runtime.

The launcher takes an exclusive lock per account, requires a positive balance and records the assignment name. It requests G4, then H100, and waits out capacity errors until Pi cancels. The runtime serves later turns until 15 minutes pass without generation. Quit Pi to request release earlier, then inspect `gslot exec <slot> -- colab sessions` after an interruption. Stop only the remaining named job. The idle timer can end a session while a long tool runs. Save local work as it proceeds.

## [01]-[AUTH]

Default `--auth=oauth2` shares one macOS Keychain slot regardless of `HOME`, so Forge's `colab` wrapper keeps ADC and session files per slot under `${XDG_STATE_HOME:-$HOME/.local/state}/colab/<slot>/`:
- `gslot colab-init <slot>` creates slot ADC in a throwaway `CLOUDSDK_CONFIG`, checks its account with `colab whoami`, and sets its quota project
- Default `~/.config/gcloud/application_default_credentials.json` stays untouched for Cloud SDK and Pulumi
- Each account requires Colab Terms of Service acceptance once in Chrome and `colaboratory.googleapis.com` enabled on its quota project
- `GOOGLE_SLOT=<slot> colab` and `gslot exec <slot> -- colab` add `--auth=adc`, slot `--config`, and `-i ~/.config/ssh/id_ed25519.pub` on `ssh`
- The wrapper sets a 90 s request timeout and the Pi launcher one assign retry, and explicit flags override each
- Keep each job's assigned name, and inspect `colab usage` for the owner
- Response 412 (concurrency) stops allocation, and 503 (capacity) repeats the G4 and H100 requests in rounds five minutes apart for up to 30 minutes, since tight request loops get an account denylisted
- `--public-api` (`COLAB_CLI_PUBLIC_API=1`) targets the public `colaboratory.googleapis.com` API

## [02]-[HARDWARE]

Read the assigned GPU, free memory and CU per hour in the runtime. GPU eligibility describes what can be requested, and a 503 on assignment is a capacity shortage. The actual device, system memory and disk determine which size of the model fits. Its smallest size needs about 245 GiB across GPU and system memory, which only G4 and H100 shapes provide. A GPU name alone cannot establish throughput.

Use Apple silicon for desktop work and Metal. Use a Colab assignment for a bounded CUDA job such as a public transcription or an interactive model. For rendering, compare device support, scene memory and a representative completed frame including setup. Keep a persistent queue on a machine that can finish the work unattended.

## [03]-[EXECUTION]

Read `colab help <command>` for installed transfer and timeout options of a separate compute task:
- Transfer the selected inputs with `colab upload` or regional Cloud Storage. Retrieve durable checkpoints before disconnecting
- Prepend binary folders to `LD_LIBRARY_PATH` (`/content/bin:/usr/lib64-nvidia:${LD_LIBRARY_PATH:-}`) so `/usr/lib64-nvidia` CUDA libs stay visible
- Match prebuilt CUDA binaries and `cudart` libraries to the driver version `nvidia-smi` reports
- `colab exec` aborts after 30 s of stdout silence, `--timeout <seconds>` sets the limit, and `--timeout 0` removes it
- Flush a periodic heartbeat from long scripts
- Use a dedicated assignment for disposable jobs, and stop the named session after retrieving results
- Save a browser notebook, then disconnect and delete its runtime

## [04]-[TUNNELS]

Forge's Pi launcher starts the official Colab SSH proxy with an ephemeral assignment, forwards the model on loopback, and starts Pi only once the model reports ready, with no public endpoint. Pi's provider entry alone allocates nothing. Keep private client material on an approved processing route.

For other tasks, use the official [Colab CLI](https://github.com/googlecolab/google-colab-cli) for the supported lifetime of the assignment. Read `colab help ssh` before configuring a different client.
