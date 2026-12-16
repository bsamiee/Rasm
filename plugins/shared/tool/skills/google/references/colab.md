# [COLAB]

Use Colab for attended CUDA jobs. Run unattended delivery jobs on a persistent worker.

## [01]-[CHAT]

- Use `gslot colab [slot]` to open Colab under the selected browser account. A saved Drive notebook runs its own revision on its own runtime
- From the project directory, run `pi-colab`, or select **Colab** in T3. It picks the account with the most compute units left, and `GOOGLE_SLOT=<slot>` names one
- Pi requests the GPU on inference and runs the packaged notebook's serving cell over SSH. The model endpoint is forwarded to loopback
- Tools run on the Pi host. Pi sends prompts, selected attachments and tool outputs to Colab over the tunnel
- Pi requests G4, then H100 when no G4 is free or a G4 fails hardware preflight. With neither free it keeps asking until the turn is stopped
- `deepseek-v4.1-flash-1214` stays closest to the original weights, and `deepseek-v4.1-flash-1214-fast` is a smaller build that loads and answers sooner. Both keep native context and vision
- Changing the model releases the GPU and starts another
- Use `GOOGLE_SLOT=<slot> colab usage` for compute-unit balance and rate. Assigned time includes downloads, loading and idle time

## [02]-[ACCOUNT]

- Accept Colab's terms in the selected account and enable `colaboratory.googleapis.com` on its quota project
- For missing or revoked credentials, run `gslot colab-init <slot>` to confirm the account and write separate Application Default Credentials (ADC)
- Use `GOOGLE_SLOT=<slot> colab <command>` to select the account's ADC and session store
- Pi needs a paid compute-unit balance, skips accounts another Pi session on this host holds, and stops when none is left
- Include Colab balances in all-slot reads with `gslot status --live` or `gslot chat --include-colab`

## [03]-[RELEASE]

- Pi keeps the GPU through local tools and requests release on cancellation, session shutdown, a provider switch or 15 idle minutes between turns
- Browser chat requests release when llama.cpp goes to sleep. Interrupt the serving cell when finished and confirm release in Manage sessions
- Pi stops leftover `pi-*` sessions of its account before allocating. If release remains unconfirmed, find it with `GOOGLE_SLOT=<slot> colab sessions`
- Release the identified assignment with `GOOGLE_SLOT=<slot> colab stop -s <session-or-endpoint>`. Relist sessions if the response is inconclusive

## [04]-[CUDA_JOBS]

- Read the assigned GPU, host memory and free disk before transferring inputs. Match CUDA binaries and libraries to the driver from `nvidia-smi`
- Transfer selected inputs with `colab upload` or Cloud Storage. Retrieve durable results before stopping the named session
- Use `colab url -s <session>` to obtain the browser connection URL of an existing CLI assignment
- Use `colab help ssh` for remote shell options and `colab help exec` for `--timeout` on commands with long gaps in output
