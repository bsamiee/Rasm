# [WORKFLOWS]

Architecture, runners, tool environments, and caches of `.github/` workflows.

- Use `docs/Infrastructure.md` for Derby's Nx remote cache, S3 bucket `cargo`, and their retention
- Use `.github/ci.jq` for CI triggers, selectors, matrix rows, and project groups
- Use `.github/deploy.jq` for Deploy plans and Pulumi update summaries
- Use `.github/release.jq` for Release tag routing and asset summaries

## [01]-[PRINCIPLES]

Rules every workflow follows:
- Top-level `permissions: {}` denies ambient grants, and each job grant past `contents: read` names its use in a trailing comment
- Write-scoped jobs pass an empty `github-token` to `setup-runner`, so `jdx/mise-action` holds no write credential
- `id-token: write` grants `GITHUB_TOKEN` no API scope, so a job holding it alone is not write-scoped
- Checkout, API, and sign-in steps in jobs longer than `NET_TIMEOUT_MINUTES` time out after it
- Cache steps take no timeout, so a slow cache misses in place of failing
- Step summaries render tables, sizes, durations, and timestamps through `.github/format.jq`, byte-identical in Parametric_Forge
- `Deploy`, `Release`, and `Host tests` queue runs (`concurrency.queue: max`), so GitHub never drops a pending run
- `Host tests` and `Release` set `cache-mode: none`, so no restored entry reaches a test host or a release file
- Unreal jobs run on Derby's `[self-hosted, unreal]` runner inside `ghcr.io/epicgames/unreal-engine:dev-slim-<engine>`
- `jactionlint` checks workflows and actions at profile `pedantic`, and `CI` and `Maintenance` check each pin against GitHub in strict online mode
- `Maintenance` checks `Cargo.lock` against RustSec advisories daily with Nx caching off, as a new advisory leaves the lock unchanged

## [02]-[CI]

`CI` runs on pull requests, pushes to `main`, and dispatches, where input `uncached` bypasses Nx task caches in every row:
- Job `plan` resolves the comparison base through `.github/actions/resolve-base`, then runs `ci.jq` `plan` over files changed since it
- `resolve-base` returns `HEAD^1` of a pull request merge ref, or the nearest first-parent ancestor with a green push run of the calling workflow
- Empty bases fire trigger `all`, so every row runs full `nx run-many` and `hk check --all`
- Rows select projects from `project-graph.json` metadata through `ci.jq` `members`, excluding Claude Code hook projects and their dependents
- Job `unreal` runs on pushes and dispatches when selector `unreal` fires, one matrix entry per Unreal Engine version in tracked `.uproject` files
- Job `gate`, named `CI`, is the required status check

## [03]-[HOST_TESTS]

`Host tests` runs one suite per dispatch on the runner holding its host application:
- `rhino-windows` installs the Rhino release candidate for `RhinoSdkMajor` on `windows-2025`, reading secrets `RHINO_EMAIL` and `RHINO_TOKEN`
- `rhino-macos`, `metal`, and `blender-ui` run on Apple silicon Macs labeled `rhino-licensed`, `metal`, and `blender-ui`, sharing one queue
- `rhino-macos` and `blender-ui` need the runner agent in the active Aqua desktop session
- `blender` runs headless on `ubuntu-26.04` with pinned `http:blender`

## [04]-[TOOLS]

Jobs install tools through `.github/actions/setup-runner`, and its input `mise-env` names one `.config/mise.ci-<env>.toml`:
- Environments stay self-contained, as mise replaces arrays (`enable_tools`, `[deps] disable`) in place of merging them across files
- Environments building the Nx graph install the pinned nightly Rust (`minimal` profile) and uv, as `cargo metadata` and uv workspaces feed the graph

## [05]-[CACHE]

Cache layers and save policies:
- Derby S3 (`runs-on/cache`) holds `.cache/pnpm`, `.cache/nuget`, Xcode compilation and SwiftPM caches, and Cargo state
- GitHub Actions caches hold per-row Nx graph data, graph analyzers, uv, vcpkg, and hosted macOS `ci-derang` and `ci-dotnet-macos` tools
- Saves run on pushes to `main` when an entry changed, after `pnpm store prune` and `uv cache prune --ci`
- `Deploy` saves its Nx graph entry on any run that changed it
- Job `caches` of `Maintenance` keeps the newest entry of each cache family per ref and cache version, and deletes the rest daily

## [06]-[DEPLOY]

`Deploy` applies `@rasm/infra`:
- Triggers are pushes to `main`, a daily digest refresh at 08:00 UTC, Doppler `deploy` webhooks (`repository_dispatch`), and dispatches
- First-attempt pushes skip job `deploy` when no change since the last green Deploy push affects `@rasm/infra:deploy`
- Job `deploy` binds environment `deploy` and signs in to Google Cloud through OIDC and Tailscale through federated identity (`tag:deploy`)

## [07]-[RELEASE]

`Release` versions and delivers projects tagged `release`:
- Dispatch inputs `specifier`, `projects`, and `dry-run` (default `true`) map to `nx release`
- Job `version` routes each new tag by project: Unreal to `unreal`, Chrome to `browser`, `attach` or `nx-release-publish` targets to `deliver`
- Jobs sign in to Chrome Web Store, NuGet, crates.io, npm, and PyPI through OIDC, and to Yak, Blender Extensions, and Cloudflare R2 through secrets
- Job `attest` attests every release asset with a digest through Sigstore

## [08]-[OBSERVABILITY]

Run summaries and artifacts:
- Each workflow writes its decisions and results to `$GITHUB_STEP_SUMMARY`, and CI rows add their failed and slowest Nx tasks
- Matrix rows upload `<row>-reports` with build logs, test results, crash dumps and reports, `project-graph.json`, and Nx task databases
- `duckdb` reads task databases through `ATTACH '<file>' (TYPE sqlite)`, `gh api` returns step timings, and `NX_PERF_LOGGING=true` profiles local runs
