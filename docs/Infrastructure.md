# [INFRASTRUCTURE]

Machines, accounts, and services `infra/` Pulumi stacks declare.

## [01]-[PRINCIPLES]

Rules every stack and machine follows:
- Stacks apply from commits on `main` through `Deploy`; local applies serve trials alone
- Secrets are generated once and read by stacks without silent rotation during applies
- Stacks write a Doppler row only where no `deploy` row references it, preventing self-triggering webhook loops
- Jobs and machines join services through OIDC federation or non-expiring scoped tokens rather than manual renewals

## [02]-[PLACES]

Each place holding state changes through one action:

| [INDEX] | [PLACE]                              | [DECIDED_BY]                                                   | [UPDATED_BY]      |
| :-----: | :----------------------------------- | :------------------------------------------------------------- | :---------------- |
|  [01]   | Owner's Mac                          | Tool versions, lock files                                      | `mise install`    |
|  [02]   | GitHub-hosted runner                 | Pushed commit                                                  | `git push`        |
|  [03]   | GitHub, Doppler, Cloudflare, tailnet | `infra/repository-stack.ts`, Doppler's sync                    | Workflow `Deploy` |
|  [04]   | Google Cloud project `rasm-release`  | `infra/repository-stack.ts`                                    | Workflow `Deploy` |
|  [05]   | Machines                             | Table `hosts` of `infra/platform-stack.ts`, mise `[bootstrap]` | Workflow `Deploy` |

## [03]-[SECRETS]

Doppler configs, GitHub security, and Sparkle R2 credentials:
- Config `ci` syncs to repository Actions secrets and `release` to GitHub environment `release`, deleting names removed from Doppler
- GitHub workflow permissions default to `read` (`WorkflowRepositoryPermissions`)
- GitHub environments `deploy` and `release` enforce custom deployment branch policies restricted to `main`
- Stack `rasm` creates a Cloudflare `AccountToken` scoped to `Workers R2 Storage Bucket Item Read` and `Write` on the Sparkle R2 bucket alone
- Stack `rasm` writes `RCLONE_S3_ENDPOINT` to GitHub `release`, and `RCLONE_S3_ACCESS_KEY_ID` and `RCLONE_S3_SECRET_ACCESS_KEY` to Doppler `release`
- GitHub environment `deploy` holds read-only Doppler service token `DOPPLER_TOKEN`, managed beside `DOPPLER_DEPLOY_TOKEN`
- Doppler `deploy` rows name provider environment variables directly, and `nx install @rasm/infra` reads local keys from Doppler `dev`
- Shared rows use Doppler references (`${ci.<NAME>}`), and `AUTHELIA_OWNER_PASSWORD_HASH` stores the bcrypt hash of `AUTHELIA_OWNER_PASSWORD`
- `<NAME>_ROOT_PASSWORD` and `<NAME>_SSH_*` sit in Doppler `deploy` and 1Password for out-of-band machine recovery
- `DOPPLER_IAC_TOKEN` reaches stacks as `DOPPLER_TOKEN`, and `GITHUB_TOKEN` authorizes GitHub provider calls, deploy webhooks, and runners

## [04]-[STACKS]

Pulumi state and operations:
- Pulumi state sits in Pulumi Cloud for `deploy` and local backend `file://$XDG_STATE_HOME/pulumi` (defaulting to `~/.local/state/pulumi`) for `install`
- `nx codegen @rasm/infra` generates Hostinger and MinIO SDKs from Terraform providers listed in `nx.metadata.pulumi.packages`
- `nx upgrade @rasm/infra` updates Terraform provider bridges, registry versions, and release assets in `nx.metadata.pulumi.assets` with digests
- Operation `up` creates missing stacks, while `preview` and `destroy` require existing stacks
- Operation `destroy` walks stacks in reverse without refreshing unreachable machines
- Stack `rasm` declares `Rasm` and adopted repositories with Doppler projects, environments, and branch configs (`import` once on adoption)
- `nx deploy @rasm/infra --operation=destroy --stack=<name>.<zone>` destroys one machine stack

## [05]-[MACHINES]

Machines, roles, and reinstall steps:
- Table `hosts` in `infra/platform-stack.ts` keys machines by DNS name, paired with `[bootstrap.remote.hosts]` in `.config/mise/config.remote.toml`
- Each machine gets DNS record `<name>.<zone>`, tailnet name `<name>`, and Pulumi stack `<name>.<zone>`
- `mise bootstrap remote` sends `.config` over Tailscale SSH as `root@<name>` under environment `machine` (and `runner` on Derby)
- Remote bootstrap runs `--only accounts,packages,files,services` so checkout-only mise tools stay off servers
- Named input `deployed` tracks `.config/mise/config.remote.toml`, `.config/xcode/sparkle.xcconfig`, and host files so `deploy` runs only on infra edits
- Role `Cache` serves Nx remote cache (30-day retention on Derby)
- Role `Bucket` serves Derby S3 bucket `cargo` (14-day retention for CI pnpm, NuGet, Xcode, and Cargo caches), writing `RUNS_ON_S3_*` and `AWS_*`
- Role `History` runs Atuin sync server, and role `NixCache` runs a private niks3 Nix binary cache backed by PostgreSQL and Cloudflare R2
- Role `Runner` runs ephemeral JIT runners and Unreal images, and role `Apps` serves Traefik, Authelia, RustFS, and Gotenberg at `office.<zone>`
- Hostinger VPS nodes earn CPU credits below 60% vCPU usage and throttle to 30% when depleted
- `[bootstrap]` sets `99lock-timeout`, mounts root `nodiscard`, masks `fstrim.timer` (guest agent trims daily), masks `rsyslog`, and bounds coredumps
- Reinstall order: destroy stack, `tscli delete device`, `hostinger vps virtual-machines recreate`, `set-hostname`, then dispatch `deploy`
- Unplanned volume loss leaves stale MinIO service accounts retired via `pulumi state delete <urn>`, and recovery uses provider console as `root`

## [06]-[IMAGES]

Container image builds and updates:
- Stack images build inline Dockerfiles with `BUILDKIT_DOCKERFILE_CHECK=error=true` inside temporary BuildKit containers removed after each deploy
- Pulled image tags live in `infra/package.json` `nx.metadata.docker.images`, updated by `nx upgrade`
- Every pulled image and `FROM` base pins `<tag>@<digest>` resolved at deploy
- Weekly systemd timers prune untagged dangling images; Docker Hub credentials (`DOCKERHUB_USERNAME`, `DOCKERHUB_TOKEN`) prevent rate limits

## [07]-[TAILNET]

Tailnet access and policy:
- `Deploy` joins as `tag:deploy` via Tailscale federated identity bound to GitHub `deploy`, writing `TAILSCALE_CLIENT_ID` and `TAILSCALE_AUDIENCE`
- Reinstalled machines join under `hosts` tags via `TAILSCALE_ENROLMENT_OAUTH_SECRET` and expose Docker and shells over Tailscale SSH without keys
- Tailnet ACLs are externally managed with a link to `infra/repository-stack.ts`, enabling auto-updates, HTTPS, MagicDNS, and member Funnel

## [08]-[NETWORK]

Routing from public DNS to containers:
- Traefik binds ports 80 and 443, redirects HTTP to HTTPS, issues ACME TLS-challenge certs, mounts `/var/run`, and routes `<service>.<zone>` CNAMEs
- Hosted apps authenticate via Authelia forward auth on sign-in paths, stripping and setting `Remote-User` and `Remote-Email`
- RustFS binds tailnet IPv4 (`127.0.0.1` locally) with `net.ipv4.ip_nonlocal_bind` and exposes public `storage.<zone>`; Docker disables `docker-proxy`

## [09]-[CACHE_SERVER]

Nx remote cache server (`nxcite/nx-cache-server`, role `Cache`):
- Serves HTTPS at `<name>.<zone>` with read-write and read-only tokens held in Doppler `ci`, referenced by `dev` and `deploy`
- Objects expire `kept` days after write (30 days on Derby) without read refresh, and incomplete uploads abort after `abort` (1 day)
- Cache buckets enforce no quota so RustFS never fails tasks on quota rejection

## [10]-[HISTORY_SERVER]

Atuin sync server (`atuinsh/atuin`, role `History`):
- Serves HTTPS at `<name>.<zone>` backed by SQLite on protected volume `atuin` with closed registration
- Each container start reconciles the owner account from Doppler `ATUIN_PASSWORD`
- Clients sync loose records via `doppler run -- atuin login -u <owner> -k "$(atuin key)"`, running `atuin logout` first after server rebuilds

## [11]-[RUNNERS]

Ephemeral self-hosted runner (`Runner` role):
- Unit `actions.runner.<label>.service` registers one-job JIT runners (`<machine>-<label>-<epoch>`) via `generate-jitconfig` using root-only `.token`
- Each unit start empties `_work`, keeps `actions-tools-<label>`, and stops wait up to `drained` (2 hours) for `Runner.Worker` exit
- `needrestart` leaves `actions.runner.*` running after library updates, and tagged Unreal engine images survive weekly dangling-image prunes

## [12]-[GOOGLE_CLOUD]

Google Cloud project `rasm-release` and OIDC federation:
- Workload identity pool and provider `github` accept OIDC tokens scoped to repository ID alone with zero static keys
- Service accounts `chrome-web-store` (`release`) and `deploy` (`deploy`) authorize through `roles/iam.workloadIdentityUser`
- Stack `rasm` writes `GOOGLE_WORKLOAD_IDENTITY_PROVIDER`, `GOOGLE_SERVICE_ACCOUNT`, and `CHROME_WEB_STORE_PUBLISHER` to GitHub environments
- Local deploys use `gcloud auth login --update-adc`, and local Chrome publishes use `gcloud auth print-access-token --impersonate-service-account`

## [13]-[UPDATES]

Machine patching and idle reboots:
- Daily timers apply Ubuntu `*-updates` and Docker packages while keeping modified conffiles (`--force-confold`)
- Non-runner hosts reboot immediately when required; `Runner` hosts disable `Automatic-Reboot` and run hourly `reboot-when-idle` checks
- `reboot-when-idle` reboots only when `/run/reboot-required` exists and no `Runner.Worker` process is active
