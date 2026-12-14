# [COLAB]

Covers remote Google Colab runtimes, kernels, file transfers, and loopback SSH tunnels through `colab` CLI (`colab help <command>` prints installed flags).

## [01]-[AUTH]

Default `--auth=oauth2` shares one macOS Keychain slot regardless of `HOME`, so Forge's `colab` wrapper keeps ADC and session files per slot under `${XDG_STATE_HOME:-$HOME/.local/state}/colab/<slot>/`:
- `gslot colab-init <slot>` mints slot ADC in a throwaway `CLOUDSDK_CONFIG`, checks its account with `colab whoami`, and sets its quota project
- Default `~/.config/gcloud/application_default_credentials.json` stays untouched for Cloud SDK and Pulumi
- Each account requires Colab Terms of Service acceptance once in Chrome and `colaboratory.googleapis.com` enabled on its quota project
- `GOOGLE_SLOT=<slot> colab` and `gslot exec <slot> -- colab` add `--auth=adc`, slot `--config`, and `-i ~/.config/ssh/id_ed25519.pub` on `ssh`
- Wrapper defaults set zero assign retries and a 90 s request timeout, and explicit flags override each
- Sessions take the name `<slot>-<tier>-<job>`
- Select accounts explicitly via `colab usage` per slot; `HTTP 412` concurrency or `HTTP 503` capacity responses stop rather than cycling accounts
- Pass `--public-api` (`COLAB_CLI_PUBLIC_API=1`) to target `colaboratory.googleapis.com` when using the public API surface

## [02]-[HARDWARE]

Match workloads to verified accelerator hardware before launching:
- Local Apple Silicon unified memory (`<=48 GiB`) beats Colab L4 (`22.5 GiB`) and T4 (`15 GiB`) on bandwidth, latency, privacy, and zero CU cost
- `G4` (`95 GiB` VRAM, `176 GiB` RAM, RT cores, NVENC) owns frontier LLMs (`>48 GiB`), Cycles OptiX (GPU denoiser), 3DGS, NVENC, and ComfyUI
- `H100` and `A100 --high-mem` (`79.2 GiB` VRAM) lack RT cores and NVENC and serve non-raytraced compute or LLM fallback alone
- `L4` serves non-LLM GPU jobs (long Whisper transcription, lightweight PyTorch/ONNX)
- High-memory CPU (`--high-mem`, no `--gpu`) stages weights via `HF_XET_HIGH_PERFORMANCE=1` (`token=False`) to regional GCS via `gcloud storage cp`
- Check VRAM right after assignment (`nvidia-smi --query-gpu=name,memory.total --format=csv,noheader`) and stop the runtime on silent downgrade

## [03]-[EXECUTION]

Runtime processes, libraries, and cleanup follow host constraints:
- Colab's runtime scanner kills `rclone` inside VMs; move data via `gcloud storage cp`, Hugging Face Xet, or `colab upload` / `colab download`
- Prepend binary folders to `LD_LIBRARY_PATH` (`/content/bin:/usr/lib64-nvidia:${LD_LIBRARY_PATH:-}`) so `/usr/lib64-nvidia` CUDA libs stay visible
- Match prebuilt CUDA binaries and `cudart` libraries to the driver version `nvidia-smi` reports
- `colab exec` aborts after 30s of stdout silence by default; pass `--timeout <seconds>` (or `0`) and flush a periodic heartbeat from long scripts
- Secrets enter kernels through `colab exec --env KEY="$VALUE"` so values stay out of notebook output and history logs
- Run a kernel-resident idle watchdog calling `google.colab.runtime.unassign()` (reads `TBE_RUNTIME_ADDR`), and verify `colab stop` leaves 0 sessions

## [04]-[TUNNELS]

Bind remote services strictly to `127.0.0.1` with bearer authentication and forward over `colab ssh --proxy-mode`:

```bash
ssh -N -o ExitOnForwardFailure=yes -o ControlMaster=no -o ControlPath=none \
  -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
  -o ProxyCommand="GOOGLE_SLOT=<slot> colab ssh --proxy-mode -s <session>" \
  -L 127.0.0.1:<local-port>:127.0.0.1:<remote-port> root@colab
```

- Override `ControlMaster=no` and `ControlPath=none` on hosts whose global SSH config enables connection multiplexing
- Keep consumer Colab runtimes free of NDA or client-confidential data; run confidential workloads locally or on Paid Tier API endpoints
