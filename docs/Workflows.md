# [WORKFLOWS]

GitHub Actions workflows, runner setup, and cache boundaries.

- Use [jq module](../.github/ci.jq) for task selection and run summaries
- Use [Nx run action](../.github/actions/nx-run/action.yml) for every Nx command whose tasks a summary reports
- Use [Release planning](../.github/release.ts) for tag routing, retries, and asset selection

## [01]-[CI]

CI runs host suites on pull requests, pushes to `main`, and dispatches. Dispatch input `uncached` bypasses Nx task caches and `profile` uploads a trace.

- CI compares a pull request with its merge base, and a push with the last successful CI run on `main` or the first commit
- Every job starts on every run, and Nx selects its affected tasks from the targets and project metadata in key `tasks` of its matrix row
- Compiler and pytest errors become annotations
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
- Action `nx-run` reports task results by target with failed tasks, in place of the report Nx writes per command, and CI adds cache states and sizes
- Deploy lists its stacks, and Release lists next versions on a dry run, released tags, and published assets
- Failed or profiled CI jobs upload reports with available test results, crash diagnostics, project graph, and Nx task database
- Use DuckDB `ATTACH '<file>' (TYPE sqlite)` to inspect the Nx task database
