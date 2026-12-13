# [WORKFLOWS]

GitHub Actions workflows, runner setup, and cache boundaries.

- Use [CI selectors](../.github/ci.jq) for paths, matrix rows, and project groups
- Use [Deploy selectors](../.github/deploy.jq) for cloud input paths
- Use [Release planning](../.github/release.ts) for tag routing, retries, and asset selection

## [01]-[CI]

CI runs on pull requests, pushes to `main`, and dispatches. Dispatch input `uncached` bypasses Nx task caches and `profile` uploads a trace.

- CI planning compares the PR merge commit with its first parent or a push with its nearest first-parent commit with a successful CI gate
- Missing comparison history schedules all rows. Each row filters Nx projects by target and project metadata
- Native rows configure CMake before graph selection. Rows with `checks` also run `nx sync:check` and `nx conformance:check`
- Unreal CI runs on pushes and dispatches on Derby’s container runner, with one row per selected engine version in tracked `.uproject` files
- Required check `CI` verifies every scheduled job and summarizes job timings. A successful main push calls Deploy through that gate

## [02]-[TOOLS]

Runner setup follows the toolchain each job uses.

- Linux and macOS use Forge’s `nix-env` action with the matrix shell, and jobs call `dev-setup <steps>` to reuse the environment the runner loaded
- Apple toolchain setup selects Xcode, checks the SDK, and verifies Metal for jobs that request it
- Swift CI and native release jobs require the complete project graph, and a missing analyzer or unreadable report stops the job
- Windows toolchain setup uses Node, pnpm, MSVC and the Windows SDK, then selects `ci-rust` or `ci-dotnet`
- Windows setup installs the frozen pnpm workspace and adds `node_modules/.bin` to PATH. The .NET variant builds the MSBuild graph analyzer
- Top-level `permissions: {}` leaves grants to jobs. Cache authentication and cloud identity use job-scoped OIDC where configured

## [03]-[CACHES]

Use [Infrastructure](Infrastructure.md) for cache service ownership.

- Runners hold a temporary Nix profile until the job ends
- Pulumi sets `UNREAL_RUNNER_TEMP` from Derby’s temporary directory in the host inventory
- Unreal mounts `UNREAL_RUNNER_TEMP` at the same path, so the host daemon follows the profile link
- Forge’s Nix action uses Niks3 for toolchain closures when a cache URL is available. CI leaves the private URL empty on fork pull requests
- GitHub Actions caches pnpm store, NuGet downloads, and vcpkg binary archives. The steps run during provisioning and finish before dependency setup
- Nx task results use the configured remote cache with write access on main pushes and read access on other CI events when a token is available
- Host tests and Release disable shared task caches. Host tests collect results from actual application runs

## [04]-[HOST_TESTS]

Dispatch Host tests on `main` with a suite name.

- `rhino-windows` installs the matching Rhino release on `windows-2025` with licensed access
- `rhino-macos`, `metal`, and `blender-ui` use Apple silicon runners labeled `rhino-licensed`, `metal`, and `blender-ui`
- `rhino-macos` and `blender-ui` require the active Aqua session. The Blender UI job resolves the installed app before entering the Nix shell
- `blender` job uses the Blender shell’s pinned Linux host and runs extension and Darkroom suites headless

## [05]-[DEPLOY]

Deploy applies `@rasm/infra` from the verified current main revision.

- CI calls Deploy after the gate. A Doppler webhook or manual dispatch can also call Deploy
- Main pushes compare cloud inputs with the last converged deployment and skip superseded revisions or revisions with no cloud changes
- Manual dispatch defaults to preview. The apply path uses environment `deploy`, Google federation, and a convergence preview before recording success

## [06]-[RELEASE]

Release versions and delivers projects tagged `release`.

- Dispatch from `main` with `specifier` and `projects`. Dry run is the default
- Version records the release commit and tags. Reruns of the same dispatch recover that commit, and delivery jobs check it out by SHA
- Delivery routes Chrome to Linux, other packages and app archives to macOS, and Unreal plugins to the engine-matched containers
- Chrome Web Store, NuGet, crates.io, npm, and PyPI use OIDC. Yak, Blender Extensions, and Sparkle R2 use release credentials
- Finalize verifies release tags and asset digests, attests uploaded files through Sigstore, and publishes the drafts after delivery succeeds

## [07]-[MAINTENANCE]

- Maintenance checks Cargo against RustSec and verifies workflow action pins daily. Jactionlint runs in strict online mode
- Scheduled and manual pin updates refresh third-party actions. A published toolchain release advances the platform input, shared actions, and both hk imports together
- Pin updates upload a patch for review. Publishing uses the `pins` environment on the default branch when dry run is disabled

## [08]-[REPORTS]

- CI summarizes planned jobs and timings in `$GITHUB_STEP_SUMMARY`
- Failed or profiled CI rows upload reports with available test results, crash diagnostics, project graph, and Nx task database
- Use DuckDB `ATTACH '<file>' (TYPE sqlite)` to inspect the Nx task database
