# [INFRASTRUCTURE]

Cloud resources, local containers, and NixOS hosts. Hosts and stacks run no backups, every state except Atuin records rebuilds from Pulumi and Forge, and recovery deploys a known-good revision.

## [01]-[CLOUD]

[Cloud program](../infra/cloud.ts) manages GitHub, Doppler, Cloudflare, 1Password, Tailscale, and Google Cloud resources of every repository row in Forge's `lib.infrastructure`, read from the input `flake.lock` pins. Pulumi Cloud holds stack `bsamiee/rasm-infra/rasm`.

- `nx dry-run @rasm/infra` previews the stack with Doppler config `deploy` and Google credentials from `gcloud auth login --update-adc`
- For apps with `hosting.config.ts`, `nx deploy <project>` targets production when `origin/main` contains `HEAD` and a preview stack otherwise
- Doppler config `deploy` supplies provider settings, and `DOPPLER_IAC_TOKEN` authenticates Doppler provider calls
- `op read` resolves the Nix cache signing key from Forge's 1Password reference with Doppler's `OP_SERVICE_ACCOUNT_TOKEN`, so CI signs with the key the hosts hold
- Each stack operation writes `$ARTIFACTS_DIR/pulumi/<stack>.json`: project, operation, result, Pulumi summary event, public outputs, and link
- `App.Binding.Webhook` states the receiver path. The cloud stack registers the Tailscale webhook at that path in the app's production stack
- Stack writes workflow values to Doppler configs `ci` and `release`, which sync to repository Actions secrets and environment `release` secrets
- GitHub environments accept the one branch or tag pattern their Forge row states
- Sparkle's R2 token reaches its updates bucket alone, environment `release` holds its rclone remote and endpoint, and Doppler `release` holds keys

## [02]-[LOCAL_CONTAINERS]

`nx install @rasm/infra` applies stack `local.rasm.localhost` with Doppler config `dev`, and Pulumi keeps local state under `$XDG_STATE_HOME/pulumi`.

On macOS, Forge forwards `/var/run/docker.sock` over one persistent root SSH connection to the Docker Engine of the host its `dockerHost` field derives, the one other NixOS host with role `agent-host`. Testcontainers connects to published ports at that host's MagicDNS name, which Forge supplies through `TESTCONTAINERS_HOST_OVERRIDE`.

- Stack containers run on the agent host's engine, and Traefik publishes on that host's `127.0.0.1`, which the Mac has no route to yet
- Traefik routes local apps over HTTPS. Authelia authenticates sign-in requests and sets `Remote-User` and `Remote-Email`
- Gotenberg answers at `https://gotenberg.rasm.localhost`
- `nx install <project>` previews apps with `hosting.config.ts` on the local stack network and uses Cloudflare R2 buckets
- `nx codegen @rasm/infra` generates the Doppler and 1Password providers
- `nx upgrade @rasm/infra` updates provider and image pins. Image pulls and base images resolve to digests

## [03]-[HOSTS]

Forge owns installation, activation, services, ports, Traefik routes, Tailscale enrollment, and secret references of each NixOS host. Pulumi applies Cloudflare DNS records from Forge's inventory, HTTPS records announcing HTTP/3 among them, and manages tailnet ACLs, MagicDNS, and HTTPS.

- Use [Parametric Forge](https://github.com/bsamiee/Parametric_Forge) host modules for services each host runs
- `redeploy switch [<host>]` activates the calling host and declared servers, or the named host, and each host retires older generations
- Derby builds x86-64 Linux paths, and ARM64 Linux paths come from the Nix cache the ARM64 CI runner fills
- Boot loader generation limits cap boot entries
- `nix run .#install -- <host>` in the Forge checkout installs a new host or replaced disk through nixos-anywhere
- Unreal jobs mount `UNREAL_RUNNER_TEMP`, Derby runner's temporary directory, at the same path so the host Nix daemon follows job profiles

## [04]-[CACHES]

- R2 bucket `nix-cache` holds signed Nix paths. The locked Forge inventory must declare Forge’s `cache` environment before Pulumi can reconcile the repositories
- Forge’s `nix-env` action configures public reads. Pulumi supplies upload credentials to Forge’s `cache` environment and Zirbana’s `registry` environment
- Nx Cache on Derby stores task results in R2 bucket `nx-cache`
- R2 aborts incomplete uploads in both buckets. Only `nx-cache` expires objects

## [05]-[GOOGLE_CLOUD]

Workload identity pool `github` in project `rasm-release` restricts GitHub OIDC by immutable repository ID. Service account bindings restrict impersonation to the `release` and `deploy` environments.

- `chrome-web-store` publishes Chrome Web Store releases from environment `release`
- `deploy` reconciles Google Cloud project and IAM resources from environment `deploy`
