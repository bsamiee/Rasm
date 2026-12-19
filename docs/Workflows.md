# [WORKFLOWS]

GitHub Actions applies cloud changes and publishes releases. Run checks and suites through the workspace toolchain on the matching host.

## [01]-[DEPLOY]

[Deploy](../.github/workflows/deploy.yml) applies cloud stacks from `main`.

- Non-Markdown pushes, Doppler webhooks and manual applies share one queue. A new pending apply replaces the previous pending apply
- Manual dispatch previews every stack by default. Previews use a separate queue and never advance the comparison base
- Each apply checks out current `main` and finds the newest first-parent commit covered by a successful apply, including `HEAD`
- Git lists paths touched since that commit, including reversions. Nx selects the affected deployment targets
- Deploy tracks Doppler changes separately. A dispatch after the last successful app reconciliation adds every hosted app's configuration to the changed paths, even when another run replaced the dispatch
- The runner comes from the pinned Forge plan in [runners.json](../.github/workflows/runners.json). With no applied ancestor, Deploy selects every stack
- After the selected operations succeed, Deploy records the checkout SHA and highest included Doppler dispatch ID as a GitHub deployment. Retries compare those records against the first-parent history of the checkout
- Infrastructure applies first. When a registered webhook path changes, Deploy publishes the new receiver path, switches the endpoint and redeploys the Worker with the replacement secret
- Google workload identity uses environment `deploy`. Cloud previews and applies refresh provider state. The summary includes the checkout SHA and locked Forge revision

## [02]-[RELEASE]

[Release](../.github/workflows/release.yml) versions and delivers projects tagged `release`.

- Dispatch from `main` with a version or conventional-commit bump and project filters. Dry runs report the next versions
- Versioning commits and tags against current `main`. Reruns recover their original commit for publication
- Chrome extensions publish from Linux. Packages and apps run on macOS when they require Xcode or native CMake and on Linux otherwise
- Unreal plugins build per engine on the self-hosted Unreal runner
- Registry jobs use workload identity or release credentials. Signed app and other designated package outputs survive a failed publish attempt
- Finalize attests uploaded asset digests and publishes drafts after the delivery jobs succeed

Use [Release planning](../.github/release.ts) for tag routing and archive selection.

Quit all running Rhino instances before `nx install <plug-in>`, then reopen Rhino. Rhino saves open toolbars on quit and can overwrite the replacement `.rui`.

## [03]-[RUNNERS]

- Linux and macOS use Forge's [Nix action](../.github/actions/nix-env/action.yml). Projects get tools and dependencies from their flake shell
- [Apple toolchain action](../.github/actions/apple-toolchain/action.yml) selects Xcode and installs Metal when missing
- Deploy can read the Nx task cache. Release uses its own builds and can reuse artifacts from earlier attempts of the same run
- Run native, browser, Blender, and Rhino suites through `nx test` and `nx test-host` in the environment each suite declares

## [04]-[MAINTENANCE]

Run `nx upgrade rasm -- platform` after publishing Forge to advance that input. A full `nx upgrade rasm` also updates the other inputs and third-party actions. The workspace target stages the flake lock, Nix action revision, runner plan, Actions lock and hk version together. Preview with the target's dry-run option.
