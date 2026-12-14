# [WORKFLOWS]

GitHub Actions workflows, runner setup, and cache boundaries.

- Use [CI selectors](../.github/ci.jq) for paths, matrix rows, and project groups
- Use [Release planning](../.github/release.ts) for tag routing, retries, and asset selection

## [01]-[CI]

CI runs on pull requests, pushes to `main`, and dispatches. Dispatch input `uncached` bypasses Nx task caches and `profile` uploads a trace.

- CI compares a PR with its merge base, and a push with the newest of its last 100 commits holding a successful CI run, else the root commit
- Each row filters Nx projects by target and project metadata, and a newer `main` push cancels the rows of the run before it
- Nx hashes the `xcode` input from the toolchain, SDK and OS build. Its consumers and their dependents run where the Apple action selected an SDK
- Native rows configure CMake before graph selection. Rows with `checks` run `nx sync:check` and `nx conformance:check`
- Unreal CI runs on pushes and dispatches on Derby’s container runner, with one row per selected engine version in tracked `.uproject` files
- Required check `CI` passes when every scheduled job passes

## [02]-[TOOLS]

Runner setup follows the toolchain each job uses.

- Linux and macOS use Forge’s `nix-env` action with the matrix shell and a job-scoped Nix profile, and jobs call `dev-setup <steps>` to reuse it
- Apple toolchain setup selects Xcode, checks the SDK, and verifies Metal for jobs that request it
- Apple CI covers Swift, Metal and macOS-only TypeScript. Tracked Xcode projects identify app roots. Nx selects affected tasks and embedded servers
- Apple CI on `main` uses Forge’s `metal` runner, Nix daemon, and signing identity. Pull requests stay on hosted runners
- Apple CI and native release jobs require the complete project graph, and a missing analyzer or unreadable report stops the job
- HarfBuzz uses Binaryen 132 with Emscripten 6.0.9. Drop the `wasm` slice override when nixpkgs pairs matching releases
- Windows toolchain setup uses Node, pnpm, MSVC and the Windows SDK, then selects `ci-rust` or `ci-dotnet`
- Windows setup installs the frozen pnpm workspace and adds `node_modules/.bin` to PATH
- Top-level `permissions: {}` leaves grants to jobs. Cache authentication and cloud identity use job-scoped OIDC where configured

## [03]-[CACHES]

Use [Infrastructure](Infrastructure.md) for cache services and CI download caches.

- Every row restores the pnpm store, NuGet packages, uv cache, and vcpkg archives it uses by lock-file key, and one row per OS saves each on a miss
- Each OS's `.NET` job saves pnpm and NuGet caches. The job configuring all presets in a family saves the vcpkg archives
- Each row keeps the plugin state of its Nx graph in the Actions cache, which plugins check against their own inputs
- Rust rows keep Cargo build state in R2 bucket `ci-cache`, keyed by toolchain and `Cargo.lock`, as it outgrows the Actions cache

- `test-host` targets never cache, and Release skips the remote cache and starts each attempt with an empty local cache

## [04]-[HOST_TESTS]

Dispatch Host tests with the Nx test host (`rhino`, `blender`, `metal`) or `rhino-windows`.

- Mac suites run on Forge's login-session runner, labeled by Nx host name, beside licensed Rhino, Blender windows, and the GPU
- `blender` runs the headless suites, then the `ui` configuration
- `metal` configures Xcode presets, runs the .NET, C++ CTest, and Swift Metal suites, then builds and checks its `bench:host` benchmarks
- `rhino-windows` installs the matching Rhino release on `windows-2025` and licenses it with the core-hour billing token
- Mac runs keep untracked caches between runs, and each suite waits for its earlier run

## [05]-[DEPLOY]

Deploy applies `@rasm/infra` from the verified current `main` revision.

- CI calls Deploy after the gate, and the Doppler config `deploy` webhook and manual dispatch call it directly
- Runs exit once `main` passes their revision. Main pushes skip a revision `nx show projects --affected -t deploy` omits `@rasm/infra` from
- Manual dispatch defaults to preview, and a manual apply requires a successful CI gate on its revision
- Applies run `pulumi up` in environment `deploy` with Google federation, and a no-change preview gates the recorded GitHub deployment

## [06]-[RELEASE]

Release versions and delivers projects tagged `release`.

- Dispatch from `main` with `specifier` and `projects`, which runs as a dry run by default
- Version records the release commit and tags. Reruns of the same dispatch recover that commit, and delivery jobs check it out by SHA
- Delivery routes Chrome to Linux, other packages and app archives to macOS, and Unreal plugins to the engine-matched containers
- Chrome Web Store, NuGet, crates.io, npm, and PyPI use OIDC. Yak, Blender Extensions, and Sparkle R2 use release credentials
- Finalize verifies release tags and asset digests, attests uploaded files through Sigstore, and publishes the drafts after delivery succeeds

## [07]-[MAINTENANCE]

- Scheduled and manual pin updates refresh third-party actions
- Published toolchain releases advance the platform input, shared actions, and both hk imports together
- Publish applies the pin patch to its pull request through environment `pins` on the default branch, and manual dispatches stay dry runs by default

## [08]-[REPORTS]

- CI summarizes planned jobs and job timings in `$GITHUB_STEP_SUMMARY`
- Failed or profiled CI rows upload reports with available test results, crash diagnostics, project graph, and Nx task database
- Use DuckDB `ATTACH '<file>' (TYPE sqlite)` to inspect the Nx task database
