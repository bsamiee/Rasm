# [INFRASTRUCTURE]

Cloud resources, local containers, and fleet operations.

## [01]-[CLOUD]

[Repository program](../infra/repository.ts) manages GitHub, Doppler, Cloudflare, Tailscale, and Google Cloud resources. Pulumi Cloud holds stack `bsamiee/rasm-infra/rasm`. The program reads the Forge inventory pinned in `flake.lock` for VPS addresses, Traefik route hosts, Actions runner temp paths, and tailnet tags.

- Run the preview from the checkout root after `nix run .#ci-deploy-setup -- pnpm`. It uses the deploy Doppler config and Google ADC
- Deploy applies the verified main revision from a clean checkout, then checks convergence with `nx dry-run @rasm/infra --configuration=converged`
- Set `PULUMI_RESULT_FILE` to append receipts with stack, revision, operation, timestamps, and resource counts for each successful invocation
- Use `nx deploy @rasm/portfolio --configuration=release` for the separate portfolio Cloudflare stack

```sh
nix develop .#ci-deploy --command pnpm exec nx dry-run @rasm/infra --skip-nx-cache
```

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
|  [02]   | Lucky  | Niks3, PostgreSQL, Atuin                 |

- Run `redeploy deploy --dry-activate <host>` to preview activation
- Run `redeploy deploy <host>` to activate through deploy-rs
- Use `redeploy install <host>` for new hosts or disk replacement. For recovery, first confirm access and a recoverable copy of service data

Forge declares service ports, Traefik routes, Tailscale enrollment, and machine secret references. Pulumi applies Cloudflare DNS records from that inventory and manages tailnet ACLs, MagicDNS, HTTPS, and member Funnel. Fleet service modules and deployment commands are in [Parametric Forge](https://github.com/bsamiee/Parametric_Forge).

## [04]-[CACHES]

- Niks3 on Lucky serves signed Nix paths from its R2 bucket. Pulumi publishes `NIKS3_SERVER_URL` to Rasm, Forge, and zirbana
- Nx Cache on Derby stores task results in RustFS and accepts separate read-only and read-write service tokens
- Rasm CI caches dependency downloads through GitHub Actions. Zirbana uses RunsOn and R2 on default-branch pushes when credentials are available
- R2 bucket `rasm-ci-cache` expires objects after 14 days and aborts incomplete multipart uploads after one day
- Zirbana’s Actions variables supply the bucket and endpoint. Doppler config `ci` supplies bucket-scoped credentials

## [05]-[GOOGLE_CLOUD]

Workload identity pool `github` in project `rasm-release` restricts GitHub OIDC by immutable repository ID. Service account bindings further restrict impersonation to the `release` and `deploy` environments.

- `chrome-web-store` publishes Chrome Web Store releases from environment `release`
- `deploy` reconciles Google Cloud project and IAM resources from environment `deploy`
- Local cloud preview uses Application Default Credentials from `gcloud auth login --update-adc`
