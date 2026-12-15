# [INFRASTRUCTURE]

Cloud resources, local containers, and NixOS hosts. Hosts and stacks run no backups, every state except Atuin records rebuilds from Pulumi and Forge, and recovery deploys a known-good revision.

## [01]-[CLOUD]

[Cloud program](../infra/cloud.ts) manages GitHub, Doppler, Cloudflare, 1Password, Tailscale, and Google Cloud resources of every repository row in Forge's `lib.infrastructure`, read from the input `flake.lock` pins. Pulumi Cloud holds stack `bsamiee/rasm-infra/rasm`.

- `nx dry-run @rasm/infra` previews the stack with Doppler config `deploy` and Google credentials from `gcloud auth login --update-adc`
- Apps with `hosting.config.ts` deploy their own Cloudflare stack, `nx deploy <project>` as a preview and `-c release` to production
- Doppler config `deploy` supplies provider settings, and `DOPPLER_IAC_TOKEN` authenticates Doppler provider calls
- Each stack operation writes `$ARTIFACTS_DIR/pulumi/<stack>.json`: project, operation, result, Pulumi summary event, public outputs, and link
- `App.Binding.Webhook` states the receiver path. The cloud stack registers the Tailscale webhook at that path in the app's production stack
- Stack writes workflow values to Doppler configs `ci` and `release`, which sync to repository Actions secrets and environment `release` secrets
- GitHub environments accept the one branch or tag pattern their Forge row states
- Sparkle's R2 token reaches its updates bucket alone, environment `release` holds bucket and endpoint, and Doppler config `release` holds keys

## [02]-[LOCAL_CONTAINERS]

`nx install @rasm/infra` applies stack `local.rasm.localhost` with Doppler config `dev` once `docker:serve` answers, and Pulumi keeps local state under `$XDG_STATE_HOME/pulumi`.

On macOS, Forge relays Docker’s socket over SSH to the Linux builder. Testcontainers connects to published ports at the VM address Forge supplies through `TESTCONTAINERS_HOST_OVERRIDE`. If the socket works but macOS reports `localNetworkDenied`, enable Local Network for the app launching the tests in System Settings → Privacy & Security.

- Traefik routes local apps over HTTPS. Authelia authenticates sign-in requests and sets `Remote-User` and `Remote-Email`
- Gotenberg answers at `https://gotenberg.rasm.localhost`
- `nx install <project>` previews apps with `hosting.config.ts` on the local stack network and uses Cloudflare R2 buckets
- `nx codegen @rasm/infra` generates the Doppler and 1Password providers
- `nx upgrade @rasm/infra` updates provider and image pins. Image pulls and base images resolve to digests

## [03]-[HOSTS]

Forge owns installation, activation, services, ports, Traefik routes, Tailscale enrollment, and secret references of each NixOS host. Pulumi applies Cloudflare DNS records from Forge's inventory, HTTPS records announcing HTTP/3 among them, and manages tailnet ACLs, MagicDNS, HTTPS, and member Funnel.

- Use [Parametric Forge](https://github.com/bsamiee/Parametric_Forge) host modules for services each host runs
- `redeploy deploy <host>` starts `nh-clean` once health checks pass, which retires older generations in the background, and the boot loader's generation limit caps boot entries
- `redeploy install <host>` installs a new host or replaced disk through nixos-anywhere
- Unreal jobs mount `UNREAL_RUNNER_TEMP`, Derby runner's temporary directory, at the same path so the host Nix daemon follows job profiles

## [04]-[CACHES]

- R2 bucket `nix-cache` holds signed Nix paths as an `s3://` store, and Pulumi writes its keys to each repository's environments
- Forge's `nix-env` action reads the cache from its public URL in every job and uploads with those keys, held by environments `cache` and `registry`
- Nx Cache on Derby stores task results in R2 bucket `nx-cache`
- Rasm CI restores pnpm store, NuGet downloads, and vcpkg binary archives from GitHub Actions caches in parallel with Nix setup
- Forge rows with `ciCache` share R2 bucket `ci-cache` through RunsOn. Actions holds bucket variables and Doppler config `ci` holds keys
- R2 lifecycles in the cloud program expire cache objects and incomplete uploads

## [05]-[GOOGLE_CLOUD]

Workload identity pool `github` in project `rasm-release` restricts GitHub OIDC by immutable repository ID. Service account bindings restrict impersonation to the `release` and `deploy` environments.

- `chrome-web-store` publishes Chrome Web Store releases from environment `release`
- `deploy` reconciles Google Cloud project and IAM resources from environment `deploy`
