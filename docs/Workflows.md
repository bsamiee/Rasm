# [WORKFLOWS]

GitHub Actions applies cloud changes and publishes releases. Run checks and suites through the workspace toolchain on the matching host.

## [01]-[DEPLOY]

[Deploy](../.github/workflows/deploy.yml) applies cloud stacks from `main`.

- Non-Markdown pushes, the daily run and manual applies share one queue. A new pending apply replaces the previous pending apply
- Pushes apply stacks affected since the newest successful push or daily run
- Nx compares both revisions, so a lockfile change selects the stacks reading the changed packages
- Every touched path selects its stacks when one changed and changed back, as a failed run can apply part of a change
- Daily runs select every stack, and so do pushes with no successful run to compare
- Pushes select every stack after a force push drops a commit deployed or tried since, as its changes can still be live
- Manual runs select every stack or the projects and patterns they name, fail when nothing matches, and never become the base of a later push
- Daily runs copy new 1Password values to Doppler and GitHub, and restore declared settings changed by hand
- Manual dispatch previews by default. Previews use a separate queue
- Runner labels come from repository variable `CI_RUNNERS`, which the infrastructure stack writes from the pinned Forge plan
- When GitHub retires a label the variable holds, run `nx deploy @rasm/infra` locally
- Infrastructure applies first. When a registered webhook path changes, Deploy publishes the new receiver path, switches the endpoint and redeploys the Worker with the replacement secret
- Google workload identity uses environment `deploy`
- Cloud previews and applies refresh provider state once per stack in a job, so the second infrastructure pass of a webhook change skips it
- The summary has a row per pass with the checkout SHA and locked Forge revision

## [02]-[RELEASE]

[Release](../.github/workflows/release.yml) versions and delivers projects tagged `release`.

- Dispatch from `main` with a version or conventional-commit bump and project filters. Dry runs report the next versions
- Versioning commits and tags against current `main`. Reruns recover their original commit for publication
- Chrome extensions publish from Linux. Chromium installs only when a selected extension captures store media
- Projects with a task needing Xcode, native CMake or an Apple-only project run on macOS, and other packages and apps on Linux
- Runner partitions work at once. When one publishes a dependency of the other, they run in dependency order and stop at the first failure
- Planning fails before any tag when projects publish after each other or after a project with no release
- Unreal plugins build per engine on the self-hosted Unreal runner. Failed jobs upload the CMake logs, AutomationTool logs and crashes of their engine
- Registry jobs use workload identity or release credentials. Signed app and other designated package outputs survive a failed publish attempt
- Finalize attests uploaded asset digests and publishes drafts after the delivery jobs succeed
- Drafts stay unpublished when a delivery job fails, times out or is cancelled. Rerun its jobs in the same run to finish the release

Use [Release planning](../.github/release.ts) for tag routing and archive selection.

Quit all running Rhino instances before `nx install <plug-in>`, then reopen Rhino. Rhino saves open toolbars on quit and can overwrite the replacement `.rui`.

## [03]-[RUNNERS]

- Linux and macOS use Forge's [Nix action](https://github.com/bsamiee/Parametric_Forge/blob/main/.github/actions/nix-env/action.yml). Projects get tools and dependencies from their flake shell
- [Apple toolchain action](../.github/actions/apple-toolchain/action.yml) selects Xcode and installs Metal when missing
- Deploy reads and writes the Nx task cache. Release uses its own builds and can reuse artifacts from earlier attempts of the same run
- Run native, browser, Blender, and Rhino suites through `nx test` and `nx test-host` in the environment each suite declares

## [04]-[MAINTENANCE]

Run `nx upgrade rasm` after publishing Forge to advance that input with the other inputs and third-party actions. The target moves the flake lock first, then the Nix action revision, runner plan and Actions lock that follow it. Preview with the target's dry-run option.
