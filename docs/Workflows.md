# [WORKFLOWS]

GitHub Actions applies cloud changes and publishes releases. Run checks and suites through the workspace toolchain on the matching host.

## [01]-[DEPLOY]

[Deploy](../.github/workflows/deploy.yml) applies cloud stacks from `main`.

- Non-Markdown pushes, the daily run and manual applies share one queue. A new pending apply replaces the previous pending apply
- Pushes apply stacks affected since the newest successful push or daily run
- Nx compares both revisions, so a lockfile change selects the stacks reading the changed packages
- Paths that changed and changed back select their stacks too, as a failed run can apply part of a change
- Daily runs select every stack, and so do pushes with no successful run to compare
- Pushes select every stack after a force push drops a commit deployed or tried since, as its changes can still be live
- Manual runs select every stack or the projects and patterns they name, fail when nothing matches, and never become the base of a later push
- Daily runs copy new 1Password values to Doppler and GitHub, and restore declared settings changed by hand
- Manual dispatch previews by default. Previews use a separate queue
- Runner labels come from repository variable `CI_RUNNERS`, which the infrastructure stack writes from the pinned Forge plan
- When GitHub retires a label the variable holds, run `nx deploy @rasm/infra` locally
- Infrastructure applies first. When a registered webhook path changes, Deploy publishes the new receiver path, switches the endpoint and redeploys the Worker with the replacement secret
- Google workload identity uses environment `deploy`
- Daily runs push and pin the flake packages `codegen` targets name for a fixed system, as the Nix cache drops unpinned paths after 30 days
- Cloud previews and applies refresh provider state once per stack in a job, so the second infrastructure pass of a webhook change skips it
- The summary has a row per pass with the checkout SHA and locked Forge revision

## [02]-[RELEASE]

[Release](../.github/workflows/release.yml) versions and delivers projects tagged `release` in one Linux job.

- Dispatch from `main` with a version or conventional-commit bump and project filters. Dry runs report the next versions
- Empty filters select every project Linux delivers. A named project that needs another system fails before any tag
- Versioning commits and tags against current `main`, and delivery builds that commit. Reruns recover it for publication
- Packages publish after the packages they depend on. Planning fails before any tag when they wait on each other
- Chromium installs only when a selected extension captures store media
- Unreal plugins build per engine on the self-hosted Unreal runner. Failed jobs upload the CMake logs, AutomationTool logs and crashes of their engine
- Publishing uses workload identity or release credentials, and a missing credential fails the run
- Attachments compare digests, so archives must have the same bytes when a rerun packs them again
- Finalize attests uploaded asset digests and publishes drafts after every archive is attached and published
- Drafts stay unpublished when a job fails, times out or is cancelled. Rerun it in the same run to finish the release

Use [Release planning](../.github/release.ts) for tag routing and job selection.

### [02.1]-[APPLE]

Mac apps and packages holding native Apple code release from a Mac with Xcode and the Developer ID identity, where `nx release` reads the whole graph:

```sh
nx release --projects=<projects> --skip-publish
doppler run --config release -- nx run-many -t attach nx-release-publish -c release -p <projects>
```

- `nx release` versions, commits, tags, pushes and writes the GitHub release
- `attach` uploads archives to that release, and `nx-release-publish` publishes packages and Sparkle feeds
- Dependencies without a tag at `HEAD` skip their publish
- Targets state the systems they run on in `metadata.platforms`, and their projects deliver where every prerequisite runs
- Sign in to npm, NuGet and Yak before publishing a package there, as trusted publishing accepts GitHub runners alone

Quit all running Rhino instances before `nx install <plug-in>`, then reopen Rhino. Rhino saves open toolbars on quit and can overwrite the replacement `.rui`.

## [03]-[RUNNERS]

- Jobs run on Linux and take tools from their flake shell through Forge's [Nix action](https://github.com/bsamiee/Parametric_Forge/blob/main/.github/actions/nix-env/action.yml)
- Deploy reads and writes the Nx task cache, and Release uses its own builds
- Run native, browser, Blender, and Rhino suites through `nx test` and `nx test-host` in the environment each suite declares

## [04]-[MAINTENANCE]

Run `nx upgrade rasm` after publishing Forge to advance that input with the other inputs, third-party actions and package catalogs. The target moves the flake lock first and runs each later step in the shell it now locks, so packages Forge builds (`LanguageExt.Core`) reach the catalog and lock files in the same run. Preview with the target's dry-run option.
