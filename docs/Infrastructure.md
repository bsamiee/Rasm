# [INFRASTRUCTURE]

Cloud resources, local containers, and fleet operations.

## [01]-[CLOUD]

[Repository program](../infra/repository.ts) manages GitHub, Doppler, Cloudflare, Tailscale, and Google Cloud resources. Pulumi Cloud holds stack `bsamiee/rasm-infra/rasm`. The program uses the Forge revision pinned in `flake.lock` for deployed VPS addresses, Traefik route hosts, and tailnet tags.

- From the repository root, run `nix develop .#ci-deploy --command pnpm exec nx dry-run @rasm/infra --skip-nx-cache` to preview with provider refresh. The command selects the existing cloud stack and requires the deploy Doppler config and Google Application Default Credentials
- The Deploy workflow applies the selected main commit to the existing stack, then runs `nx dry-run @rasm/infra --configuration=converged`
- Set `PULUMI_RESULT_FILE` to append a JSON Lines record of the stack, checkout revision, operation, timestamps, and resource counts from each successful invocation
- Deploy the portfolio Cloudflare stack with `nx deploy @rasm/portfolio --configuration=release`

Rasm's GitHub environments restrict deploy and release to `main`. Zirbana's release environment accepts `v*` tags. The stack reads provider settings from Doppler config `deploy` and uses `DOPPLER_IAC_TOKEN` for Doppler provider calls. The webhook listens to `deploy`. The stack writes workflow values to `ci` and `release`, which sync to repository and environment Actions secrets respectively.

Sparkle uses a token scoped to its updates bucket. GitHub environment `release` receives `RCLONE_S3_ENDPOINT`, and Doppler config `release` receives the access key and secret.

## [02]-[LOCAL_CONTAINERS]

`nx install @rasm/infra` reads Doppler config `dev`, waits for `docker:serve`, and applies stack `local.rasm.localhost`. Pulumi stores local state under `$XDG_STATE_HOME/pulumi`, defaulting to `~/.local/state/pulumi`.

- Traefik routes local apps over HTTPS. Authelia authenticates sign-in requests and sets `Remote-User` and `Remote-Email`
- RustFS binds its S3 port to loopback. Gotenberg answers at `https://office.rasm.localhost`
- `nx install @rasm/portfolio` builds a local preview and reads network and storage outputs from the local infrastructure stack
- `nx codegen @rasm/infra` generates the MinIO provider
- `nx upgrade @rasm/infra` updates the managed provider and image pins. Image pulls and base images resolve to digests

## [03]-[FLEET]

Forge owns NixOS installation, activation, service configuration, and recovery for Derby and Lucky.

| [INDEX] | [HOST] | [SERVICES]                               |
| :-----: | :----- | :--------------------------------------- |
|  [01]   | Derby  | Nx cache, RustFS, Unreal Actions runners |
|  [02]   | Lucky  | Niks3, PostgreSQL, Atuin, Restic backups |

- Run `redeploy deploy --dry-activate <host>` to preview activation
- Run `redeploy deploy <host>` to activate through deploy-rs
- Run `redeploy health --deep <host>` after activation
- Check backups and recovery access before using `redeploy install <host>` for installation or recovery. `--force-wipe` authorizes disk deletion

Forge declares service ports, Traefik routes, Tailscale enrollment, and machine secret references. Pulumi applies Cloudflare DNS records from that inventory and manages tailnet ACLs, MagicDNS, HTTPS, and member Funnel. Fleet service modules and deployment commands are in [Parametric Forge](https://github.com/bsamiee/Parametric_Forge).

## [04]-[CACHES]

- Niks3 on Lucky serves signed Nix paths from its R2 bucket. Pulumi publishes `NIKS3_SERVER_URL` to Rasm, Forge, and zirbana
- Nx Cache on Derby stores task results in RustFS and accepts separate read-only and read-write service tokens
- Rasm CI caches dependency directories through GitHub Actions cache. Zirbana uses RunsOn with the existing `rasm-ci-cache` R2 bucket on default-branch pushes when credentials are available
- The R2 package cache expires objects after 14 days and aborts incomplete multipart uploads after a day. Zirbana's Actions variables supply the bucket and endpoint. Its Doppler `ci` config supplies the bucket-scoped credentials
- Retire Rasm's four RunsOn Actions variables and two Doppler credential copies after the Actions cache workflow reaches `main` and older CI runs finish. The cloud preview should preserve the bucket, lifecycle, token, and zirbana wiring

## [05]-[GOOGLE_CLOUD]

Workload identity pool `github` in project `rasm-release` restricts GitHub OIDC by immutable repository ID. Service account bindings further restrict impersonation to the `release` and `deploy` environments.

- `chrome-web-store` publishes Chrome Web Store releases from environment `release`
- `deploy` reconciles Google Cloud project and IAM resources from environment `deploy`
- Local cloud preview uses Application Default Credentials from `gcloud auth login --update-adc`
