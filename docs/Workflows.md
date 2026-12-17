# [WORKFLOWS]

GitHub Actions workflows, runner setup, and cache boundaries.

- Use [jq module](../.github/ci.jq) for task selection, run records, annotations, and summaries
- Use [Nx run action](../.github/actions/nx-run/action.yml) for every Nx command a summary reports
- Use [Job summary action](../.github/actions/job-summary/action.yml) for the last step of every job that runs Nx tasks
- Use [Release planning](../.github/release.ts) for tag routing, retries, and asset selection

## [01]-[CI]

CI runs host suites on pull requests, pushes to `main`, and dispatches. Dispatch input `uncached` skips Nx task caches and `profile` uploads a trace.

- Each job compares a push with the newest earlier commit where a push run of its workflow passed that exact job
- Pull requests compare with their merge base, and a job with no earlier pass compares with the first commit
- Every job starts on every run, and Nx selects affected tasks by each selection of targets and project metadata in its matrix row key `tasks`
- Batches whose targets all set `parallelism: false` stream their output unprefixed, so host suite output reaches the log as it prints
- Action `nx-run` runs every command it receives under the problem matchers of `.github/matchers/` and exits with the last failing code
- Commands needing an earlier command's result run in a later step, which that failure skips
- Failed tasks whose output no matcher or tool annotated add one annotation at the first workspace file they name
- Unreal CI runs on `main` on a self-hosted container runner, one job per engine version a project declares, Nx selecting its tasks

## [02]-[TOOLS]

Runner setup follows the toolchain each job uses.

- Linux and macOS use Forge’s `nix-env` action with the matrix shell and a job-scoped Nix profile, and jobs call `dev-setup <steps>` to reuse it
- Apple toolchain setup selects Xcode, checks the SDK, and verifies Metal for jobs that request it
- HarfBuzz builds pin Binaryen in the `wasm` slice, until nixpkgs pairs Emscripten with a matching Binaryen release
- Native release jobs require the complete project graph, and a missing analyzer or unreadable report stops the job
- Windows toolchain setup installs Node, pnpm, and .NET, the frozen pnpm workspace, and `node_modules/.bin` on PATH before task selection
- Windows build tools (LLVM, ClangSharp, icon tools) and Rhino install after selection when tasks run, as Nx hashes tool versions on cache hits
- One cache keyed by the pinned releases holds the Windows build tools
- Windows installs the Rhino daily at the lower bound of `RhinoSdkLine`, and job `windows-versions` uploads its SDK packages for restores
- Crash dump analysis installs `dotnet-dump` only when a dump exists
- Top-level `permissions: {}` leaves grants to jobs. Cache authentication and cloud identity use job-scoped OIDC where configured

## [03]-[CACHES]

Use [Infrastructure](Infrastructure.md) for cache services and CI download caches.

- Jobs restore the pnpm, NuGet, uv, Playwright, Roslyn, and Windows build tool caches they use from R2 bucket `ci-cache`
- Pushes to `main` save each cache on a miss after the tasks run, cancelled jobs excepted
- Each job keeps the plugin state of its Nx graph in the same bucket, which plugins check against their own inputs
- `test-host` targets never cache, and Release skips the remote cache and starts each attempt with an empty local cache

## [04]-[DEPLOY]

Deploy applies cloud stacks from `main` on pushes, dispatches, and the Doppler config `deploy` webhook.

- Pushes compare with the newest earlier commit where job `Apply stacks` passed, and Nx selects the affected stacks and hosted apps
- Manual dispatch defaults to a preview of every stack
- Webhook runs redeploy hosted apps without `@rasm/infra`, as applying it writes secrets that call the webhook again
- Applies run in environment `deploy` with Google federation, and record no deployment, so the environment holds no URL

## [05]-[RELEASE]

Release versions and delivers projects tagged `release`.

- Dispatch from `main` with `specifier` and `projects`, which runs as a dry run by default
- Version commits onto the newest `main` at push and tags it, stopping when released sources changed since dispatch or version files conflict
- Reruns of the same dispatch recover that commit, and publish jobs check it out by SHA
- Job `browser` publishes Chrome extensions from Linux, `packages` publishes packages and app archives, and `unreal` builds per engine
- Job `packages` runs on macOS when a project needs Xcode or CMake, else on Linux
- Chrome Web Store, NuGet, crates.io, npm, and PyPI use OIDC. Yak, Blender Extensions, and Sparkle R2 use release credentials
- Finalize verifies release tags and asset digests, attests uploaded files through Sigstore, and publishes the drafts after every publish job succeeds

## [06]-[MAINTENANCE]

`nx upgrade` moves third-party action pins and the `platform` flake input. The `nix-env` action pin takes the revision `flake.lock` holds.

## [07]-[LAYOUT]

Workflow and action files share one key order, and `oxfmt` owns indentation and quoting:
- Workflows -> `name`, `description`, `run-name`, `on`, `concurrency`, `cache-mode`, `permissions`, `env`, `defaults`, `jobs`
- Jobs -> `name`, `needs`, `if`, `strategy`, `runs-on`, `timeout-minutes`, `concurrency`, `environment`, `permissions`
- Job bodies -> `container`, `env`, `outputs`, `steps`, after the keys above
- Steps -> `id`, `name`, `if`, `background`, `timeout-minutes`, `uses`, `shell`, `env`, `with`, `run`, `wait`
- Actions -> `name`, `description`, `inputs`, `outputs`, `runs`
- `env`, `with`, and job `outputs` -> keys in alphabetical order, except where an anchor must precede its alias

Dividers and comments follow the file organization rules:
- Full dividers padded to column 90 open top-level sections (`[WORKFLOW]`, `[JOBS]`, `[ACTION]`, `[INPUTS]`, `[OUTPUTS]`, `[RUNS]`)
- Short dividers open each job group, named by what its jobs check or deliver (`[LINUX]`, `[WINDOWS]`, `[UNREAL]`)
- Jobs past eight steps divide steps into phases: `[SETUP]`, `[TASKS]`, `[STORES]`, `[PACK]`, `[STACKS]`, `[RELEASE]`, `[PUBLISH]`, `[REPORTS]`
- Comments state intent the keys cannot show, and each `permissions` grant names what needs it in a trailing comment
- Anchors name the value they hold (`&checkout`, `&bucket`), and a value repeated inside one file takes an anchor at its first use

Names open every log and summary, and state only what the label, the GitHub page, or another field leaves out:
- Workflows take one word, and `description` states what the workflow tests or delivers
- Job names state what a job checks or delivers in at most 24 characters, as the run graph cuts longer names
- Step names open with an imperative verb, name their object without articles, and take counts from earlier outputs (`Run 12 affected tasks`)
- CI runs keep the commit subject or pull request title, and Deploy and Release run names state their operation and scope
- Step ids and outputs are lowercase words joined by hyphens, and job environment variables are uppercase words joined by underscores

## [08]-[REPORTS]

Every job that runs Nx tasks ends with action `job-summary`, and its page reads from outcome to detail:
- Outcome line -> failed count in red and skipped count in gray, else Passed, then tasks or stacks and Nx command time
- Bar -> one bar of task states with its counts beside it
- Failed or cancelled job without a failed task -> outcome line naming the job state, so a broken setup or a timeout never reads as idle
- Sections -> one line each whose title answers its question, with the detail folded, the first five failures open, and the rest in a nested fold

`ci.jq` draws failed, skipped, passed, and cached tasks as MathJax rules in pale red, blue, green, and pink, splitting a fixed width by share with 1+ cells per present state, and writes the counts as plain text beside the bar, so the summary reads where math does not render

| [INDEX] | [SECTION] | [LINE_ANSWERS]                            | [FOLD_HOLDS]                                              |
| :-----: | :-------- | :---------------------------------------- | :-------------------------------------------------------- |
|  [01]   | Failed    | Failed and skipped task names             | Error, source line, time, rerun command, log and reports  |
|  [02]   | Stacks    | Stacks and projects Pulumi never reached  | Result, changes, outputs, time, and Pulumi link per stack |
|  [03]   | Projects  | Projects that ran and the longest project | Targets, results, and task time per project               |
|  [04]   | Time      | Longest task and its share of task time   | Ten longest tasks with their share                        |
|  [05]   | Caches    | Store states and remote cache mode        | Store states with sizes on disk, cached tasks by target   |
|  [06]   | Changes   | Commits since the base and tasks selected | Commits, reason per selected task, comparison, selection  |
|  [07]   | Tools     | Runner, Nix shell, and Nx release         | Every tool version the job recorded                       |

- Logs hold Nx's own output, one fold per task or batch and a closing list of failed tasks
- Action `nx-run` keeps one record per Nx command in `$RUNNER_TEMP/nx-records.jsonl` with each failure's error line and source line
- Failed commands keep their task graph, naming the tasks Nx never started
- Deploy passes the stack results under `$ARTIFACTS_DIR/pulumi` to `job-summary`, whose Stacks section reads them as Pulumi wrote them
- Source lines resolve tracked symlinks and link the checked-out commit, so a link opens the file GitHub shows
- Release writes next versions on a dry run, tagged releases on a real run, and published assets with their attestation
- Failed, cancelled, or profiled CI jobs upload available test results, crash diagnostics, timing traces, and the project graph
