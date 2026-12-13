# [INFRASTRUCTURE]

Cloud resources, local containers, and fleet operations. Hosts and stacks run no backups, every state except Atuin records rebuilds from Pulumi and Forge, and recovery deploys a known-good revision.

## [01]-[CLOUD]

[Repository program](../infra/repository.ts) manages GitHub, Doppler, Cloudflare, Tailscale, and Google Cloud resources of Rasm, Parametric Forge, and zirbana. Pulumi Cloud holds stack `bsamiee/rasm-infra/rasm`. The program reads Forge's `lib.infrastructure` and inventory from the input `flake.lock` pins for host addresses, route hostnames, runner temporary directories, tailnet tags, the Nx cache URL, Forge's Doppler config, and repositories that use the Nix cache.

- `nx dry-run @rasm/infra` previews the stack with Doppler config `deploy` and Google credentials from `gcloud auth login --update-adc`
- Apps with `hosting.config.ts` deploy their own Cloudflare stack, `nx deploy <project>` as a preview and `-c release` to production
- Doppler config `deploy` supplies provider settings, and `DOPPLER_IAC_TOKEN` authenticates Doppler provider calls
- Stack writes workflow values to Doppler configs `ci` and `release`, which sync to repository Actions secrets and environment `release` secrets
- GitHub environments accept `main` alone, except zirbana's `release`, which accepts `v*` tags
- Sparkle's R2 token reaches its updates bucket alone, environment `release` holds bucket and endpoint, and Doppler config `release` holds keys

## [02]-[LOCAL_CONTAINERS]

`nx install @rasm/infra` applies stack `local.rasm.localhost` with Doppler config `dev` once `docker:serve` answers, and Pulumi keeps local state under `$XDG_STATE_HOME/pulumi`.

- Traefik routes local apps over HTTPS. Authelia authenticates sign-in requests and sets `Remote-User` and `Remote-Email`
- RustFS binds its S3 port to loopback. Gotenberg answers at `https://office.rasm.localhost`
- `nx install <project>` builds a local preview of an app with `hosting.config.ts` from network and storage outputs of the local stack
- `nx codegen @rasm/infra` generates the MinIO provider
- `nx upgrade @rasm/infra` updates provider and image pins. Image pulls and base images resolve to digests

## [03]-[FLEET]

Forge owns installation, activation, services, ports, Traefik routes, Tailscale enrollment, and secret references of each NixOS host. Pulumi applies Cloudflare DNS records from Forge's inventory and manages tailnet ACLs, MagicDNS, HTTPS, and member Funnel.

- Use [Parametric Forge](https://github.com/bsamiee/Parametric_Forge) host modules for services each host runs
- Hosts keep one generation and one boot entry, and `redeploy deploy <host>` retires older generations once health checks pass
- `redeploy install <host>` installs a new host or replaced disk through nixos-anywhere
- Unreal jobs mount `UNREAL_RUNNER_TEMP`, Derby runner's temporary directory, at the same path so the host Nix daemon follows job profiles

## [04]-[CACHES]

- R2 bucket `nix-cache` holds signed Nix paths as an `s3://` store, and Pulumi syncs its keys to each repository using the cache
- Forge's `nix-env` action reads and writes the cache with those keys, and a job without them, a fork pull request among them, runs with no cache
- Nx Cache on Derby stores task results in RustFS
- Rasm CI restores pnpm store, NuGet downloads, and vcpkg binary archives from GitHub Actions caches in parallel with Nix setup
- Zirbana's RunsOn cache uses R2 bucket `rasm-ci-cache`, with bucket variables in zirbana's Actions and keys in its Doppler config `ci`
- R2 lifecycles in the repository program expire cache objects and incomplete uploads

## [05]-[GOOGLE_CLOUD]

Workload identity pool `github` in project `rasm-release` restricts GitHub OIDC by immutable repository ID. Service account bindings restrict impersonation to the `release` and `deploy` environments.

- `chrome-web-store` publishes Chrome Web Store releases from environment `release`
- `deploy` reconciles Google Cloud project and IAM resources from environment `deploy`
