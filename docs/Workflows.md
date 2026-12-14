# [WORKFLOWS]

GitHub Actions workflows, runner setup, and cache boundaries.

- Use [CI matrix](../.github/ci-matrix.json) for the runner, shell, caches, and Nx plugins of each CI job
- Use [jq module](../.github/ci.jq) for job selection, task selection, and run summaries
- Use [Release planning](../.github/release.ts) for tag routing, retries, and asset selection

## [01]-[CI]

CI runs host suites on pull requests, pushes to `main`, and dispatches. Dispatch input `uncached` bypasses Nx task caches and `profile` uploads a trace.

- CI compares a pull request with its merge base, and a push with the last successful CI run on `main`
- Jobs start when a changed file matches their globs in `.github/path-filters.json`, and every job starts on a dispatch or a toolchain change
- `nx sync` writes `.github/path-filters.json` from the projects, targets, and metadata `nx.json` states under `sync.generatorOptions`
- Each job runs the affected targets of its filter and turns compiler and pytest errors into annotations
- Unreal CI runs on `main` on a self-hosted container runner, with one job per engine version its affected projects declare

## [02]-[TOOLS]

Runner setup follows the toolchain each job uses.

- Linux and macOS use Forge’s `nix-env` action with the matrix shell and a job-scoped Nix profile, and jobs call `dev-setup <steps>` to reuse it
- Apple toolchain setup selects Xcode, checks the SDK, and verifies Metal for jobs that request it
- Native release jobs require the complete project graph, and a missing analyzer or unreadable report stops the job
- HarfBuzz uses Binaryen 132 with Emscripten 6.0.9. Drop the `wasm` slice override when nixpkgs pairs matching releases
- Windows toolchain setup installs Node, pnpm, uv, MSVC, CMake, and LLVM, and .NET tools where a job requests them
- Windows setup installs the frozen pnpm workspace and adds `node_modules/.bin` to PATH
- Top-level `permissions: {}` leaves grants to jobs. Cache authentication and cloud identity use job-scoped OIDC where configured

## [03]-[CACHES]

Use [Infrastructure](Infrastructure.md) for cache services and CI download caches.

- Jobs restore the pnpm, NuGet, uv, Roslyn, and ClangSharp caches they use from R2 bucket `ci-cache`, and pushes to `main` save them on a miss
- Each job keeps the plugin state of its Nx graph in the same bucket, which plugins check against their own inputs
- `test-host` targets never cache, and Release skips the remote cache and starts each attempt with an empty local cache

## [04]-[DEPLOY]

Deploy applies cloud stacks from `main` on pushes, dispatches, and the Doppler config `deploy` webhook.

- Pushes apply stacks affected since the last successful Deploy run
- Manual dispatch defaults to a preview of every stack
- Webhook runs redeploy hosted apps without `@rasm/infra`, as applying it writes secrets that call the webhook again
- Applies run in environment `deploy` with Google federation

## [05]-[RELEASE]

Release versions and delivers projects tagged `release`.

- Dispatch from `main` with `specifier` and `projects`, which runs as a dry run by default
- Version records the release commit and tags. Reruns of the same dispatch recover that commit, and publish jobs check it out by SHA
- Job `browser` publishes Chrome extensions from Linux, `packages` publishes packages and app archives from macOS, and `unreal` builds per engine
- Chrome Web Store, NuGet, crates.io, npm, and PyPI use OIDC. Yak, Blender Extensions, and Sparkle R2 use release credentials
- Finalize verifies release tags and asset digests, attests uploaded files through Sigstore, and publishes the drafts after every publish job succeeds

## [06]-[MAINTENANCE]

`nx upgrade` moves third-party action pins and the `platform` flake input. The `nix-env` action pin takes the revision `flake.lock` holds.

## [07]-[REPORTS]

- Every run writes its summary to `$GITHUB_STEP_SUMMARY` through def `section` in `.github/ci.jq`, a title line with totals over one table
- CI lists jobs with the changed files that start them, then each job's task results by target, failed tasks, and cache states and sizes
- Deploy lists its stacks, and Release lists next versions on a dry run, released tags, and published assets
- Failed or profiled CI jobs upload reports with available test results, crash diagnostics, project graph, and Nx task database
- Use DuckDB `ATTACH '<file>' (TYPE sqlite)` to inspect the Nx task database
