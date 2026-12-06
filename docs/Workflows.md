# [WORKFLOWS]

Architecture, runner selection, tool environments, caching, and operations of `.github/` workflows.

## [01]-[PRINCIPLES]

Rules every workflow follows:
- Unreal jobs use Derby's self-hosted runner, manual Mac host suites use labeled Apple silicon runners, and other jobs use GitHub-hosted runners
- Top-level `permissions: {}` denies ambient grants, and each job declares only permissions its steps require
- Write-scoped jobs pass an empty `github-token` to `setup-runner` so `jdx/mise-action` holds no write credential
- Jobs install only tools their own steps read through single self-contained `mise.ci-*.toml` allowlists
- Ordinary CI shares one Derby Nx remote cache with the owner's Mac (read-only on pull requests, read-write on pushes and manual runs)
- Derby Nx remote cache retains task outputs for 30 days, and Derby S3 bucket `cargo` retains pnpm, NuGet, Xcode, and Cargo caches for 14 days
- GitHub Actions caches retain graph, analyzer, uv, vcpkg, and macOS mise tool caches
- `Deploy` and `Release` queue runs (`queue: max`) so GitHub never drops an intermediate request
- Manual host suites and `Release` bypass Nx task caches (`cache-mode: none`) for fresh verification and clean artifacts

## [02]-[CI]

`CI` planning, comparison bases, and checkouts:
- Pull request runs cancel superseded runs per ref; pushes and manual dispatches keep independent concurrency groups
- Job `plan` runs on `ubuntu-slim` with `filter: tree:0` and resolves comparison base via `.github/actions/resolve-base`
- `plan` emits dynamic JSON matrices (`matrix` and Unreal `engines`) from changed file paths
- Pull requests resolve base via `HEAD^1` or `git merge-base`, merge groups use `merge_group.base_sha`, and pushes query green runs via `gh run list`
- Manual `checks` dispatches and pushes without a prior green ancestor leave `base` empty and run full `nx run-many` and `hk check --all`
- Shared workspace or Nx plugin changes enable every matrix row; scoped edits boot only affected runners and skip unaffected platforms
- Matrix rows use partial clones (`filter: blob:none`), disable default-branch advice and rename detection, and set `HK_LIBGIT2=false`

## [03]-[CI_JOBS]

Ordinary `CI` splits work across 17 dynamic matrix rows and conditional `unreal`, selecting projects from `project-graph.json` `metadata` and `targets`:
- `Lint` (`ubuntu-26.04`, `ci-lint`) runs cross-ecosystem `hk check` (ast-grep, oxfmt, stylelint, tombi, ryl, shellcheck, shfmt, jactionlint, pkl)
- `Lint Java` (`ubuntu-26.04`, `ci-java`) boots only on `*.java` or `.config/pmd.xml` edits, running `javac` (ErrorProne, NullAway), `pmd`, formatter
- `Linux TS` (`ubuntu-26.04`, `ci-ts`) runs TypeScript, Vite, Vitest, Storybook, Chrome, UXP (`adobe`), Pulumi, Docker, and Cloudflare projects
- `Linux TS` also runs root `check--typescript`, `check--jscpd`, `check--mise`, `nx sync:check`, and background `nx conformance:check`
- `Linux Python` (`ubuntu-26.04`, `ci-python`) runs Python, Blender pack/check, `tests/products/developer/nx/python`, `check--python`, Python `hk`
- `Linux .NET` (`ubuntu-26.04`, `ci-dotnet`) runs Linux .NET projects, `tests/products/developer/nx/dotnet`, root `check--dotnet`, and .NET `hk`
- `Linux C++` (`ubuntu-26.04`, `ci-cpp`) configures CMake `llvm`, runs C++ projects, secondary presets, `tests/products/developer/nx/cpp`, C++ `hk`
- `Rust check` and `Rust test` (`ubuntu-26.04`, `ci-rust`) split clippy/dylint/doc/`check--rust` from test+build+`tests/products/developer/nx/rust`
- `Rust Windows` (`windows-2025`, `ci-rust`) runs `check --configuration=clippy`, and `Rust macOS` (`xcode-27`, `ci-derang`) runs macOS `derang` tests
- `Browser` (`ubuntu-26.04`, `ci-browser`) runs Playwright, WebDriver, and `host == "browser"` projects outside batching (`NX_BATCH_MODE=false`)
- `macOS Swift` (`xcode-27`, `ci-apple`) runs Swift, Xcode, and Darwin TypeScript projects, `nx sync:check`, `nx conformance:check`, and Apple `hk`
- `macOS .NET` (`xcode-27`, `ci-dotnet-macos`) configures CMake `xcode`, runs Darwin .NET `check,test,build,pack`, `nx sync:check`, and conformance
- `macOS C++ LLVM`, `macOS C++ Xcode build`, and `macOS C++ Xcode lint` (`xcode-27`, `ci-cpp`) run LLVM, Xcode build+test, and Xcode lint in parallel
- `Windows` (`windows-2025`, `ci-dotnet`) runs `win32` .NET `check,test,build` (excluding `metal`) without background steps (`event.json` locks)
- Claude Code hook projects (`claude-code` host or technology owners and dependents) stay excluded on CI runners
- `unreal` runs on `[self-hosted, unreal]` on pushes and manual runs only inside `ghcr.io/epicgames/unreal-engine:dev-slim-<engine>`
- Gate job `CI` (`ubuntu-slim`, `permissions: {}`) requires `plan`, `check`, and `unreal` to finish `success` or `skipped`

Manual host suites in [CI](../.github/workflows/ci.yml) run under `workflow_dispatch` input `suite` (default `checks`):

| [INDEX] | [SUITE]         | [RUNNER_AND_PREREQUISITES]                                                               |
| :-----: | :-------------- | :--------------------------------------------------------------------------------------- |
|  [01]   | `blender`       | Hosted Linux CPU using pinned `http:blender` from `.config/mise.lock`                    |
|  [02]   | `blender-ui`    | Apple silicon Mac labeled `blender-ui` running in active Aqua desktop session            |
|  [03]   | `rhino-windows` | Hosted Windows with `RHINO_EMAIL` and `RHINO_TOKEN`, installing RC for `RhinoSdkVersion` |
|  [04]   | `rhino-macos`   | Apple silicon Mac labeled `rhino-licensed` with licensed Rhino in Aqua                   |
|  [05]   | `metal`         | Apple silicon Mac labeled `metal` with Xcode; job installs .NET `macos` workload         |

## [04]-[TOOLS]

Composite actions and lean mise environments:
- Workflows invoke `.github/actions/resolve-base` and `.github/actions/setup-runner` via `$/` paths without YAML anchors in composite actions
- `setup-runner` frees Linux disk space under 40 GiB, configures `TMPDIR`, Windows `<drive>/mise`, and container tool-cache paths
- `setup-runner` restores analyzer and uv caches, runs `jdx/mise-action`, installs Xcode `MetalToolchain` when requested, and saves caches on `main`
- Fifteen self-contained `.config/mise.ci-*.toml` allowlists prevent mise array replacement conflicts and omit unused tools (`http:emsdk`)
- Non-Rust CI environments set `RUSTUP_TOOLCHAIN = "stable"` and override `[hooks] postinstall` so graph probing reuses preinstalled runner `cargo`
- Only `ci-ts` (`conda:zsh`) and `ci-derang` (`http:lldb`) declare CI-only `[tools]` rows and `.lock` files (`mise.ci-ts.lock`, `mise.ci-derang.lock`)

## [05]-[CACHE]

Cache layers and save policies:
- Derby S3 (`runs-on/cache`, 14-day retention) stores `.cache/pnpm`, `.cache/nuget`, Xcode `CompilationCache.noindex`, SwiftPM packages, Cargo state
- GitHub Actions caches store per-row Nx project graph data (omitting `cache`, `*.db*`, `xcode-packages`, `file-map.json`), analyzers, uv, vcpkg, mise
- Cache saves run only on pushes to `main`, running `pnpm store prune` and `uv cache prune --ci` before saving

## [06]-[DEPLOY]

`Deploy` triggers, gating, and convergence:
- Runs on pushes to `main`, daily at 08:00 UTC for moved digests, Doppler `deploy` webhooks (`repository_dispatch: deploy`), and manual dispatches
- First-attempt pushes run `affected` (`ubuntu-26.04`, `ci-deploy`) to verify whether `@rasm/infra:deploy` is affected since last green deploy
- Job `deploy` binds GitHub `deploy` (`main` only), authenticating to Google Cloud via OIDC and Tailscale via federated identity (`tag:deploy`)
- `deploy` runs `mise bootstrap remote`, applies `nx deploy @rasm/infra`, checks drift via `nx dry-run @rasm/infra -c converged`, prunes builders

## [07]-[RELEASE]

`Release` versioning and parallel delivery channels:
- Manual `workflow_dispatch` accepts `specifier`, `projects`, and `dry-run` (default `true`)
- Job `version` (`xcode-27`, `ci-release`) checks out full history, configures CMake presets, runs `nx release --skip-publish`, classifies tags
- `browser` (`ubuntu-26.04`), `deliver` (`xcode-27`), and `unreal` (`[self-hosted, unreal]`) run in parallel under `release` (`deployment: false`)
- `browser` attaches Chrome archives and Playwright store media to GitHub Releases and publishes via Google Cloud OIDC to Chrome Web Store
- `deliver` conditionally configures CMake presets and Apple certs, runs `attach -c release`, and runs OIDC logins for NuGet and crates.io
- `deliver` runs `nx-release-publish -c release` for npm, PyPI, NuGet, crates.io, Yak, Blender Extensions, and Cloudflare R2 Sparkle feeds (`rclone`)
- `unreal` attaches per-engine Unreal plugin archives to GitHub Releases

## [08]-[MAINTENANCE]

Weekly Sunday 09:00 UTC `Maintenance` jobs:
- `advisories` (`ubuntu-26.04`, `ci-rust`) runs `nx run rasm:check--rust -c advisories` uncached to catch new advisories on unchanged locks
- `prune-caches` (`ubuntu-slim`, `actions: write`) removes superseded caches per prefix and PR caches idle over 3 days, writing `$GITHUB_STEP_SUMMARY`

## [09]-[TIMINGS]

Run observability and artifacts:
- `plan` writes the selected matrix table to `$GITHUB_STEP_SUMMARY`, and Nx rows append a top-10 task table from `.cache/nx/workspace-data/*.db`
- Matrix rows upload `<row>-reports` with CMake, vcpkg, `.NET` TRX/dumps, Playwright, Vitest, `.xcresult`, `.ips`, `project-graph.json`, `*.db*`
- `duckdb` queries task databases via `ATTACH '<file>' (TYPE sqlite)`, `gh api` exposes step timings, and `NX_PERF_LOGGING=true` profiles local runs
