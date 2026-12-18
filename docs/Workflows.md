# [WORKFLOWS]

GitHub Actions applies cloud changes and publishes releases. Run checks and suites through the workspace toolchain on the matching host.

## [01]-[DEPLOY]

[Deploy](../.github/workflows/deploy.yml) applies cloud stacks from `main`.

- Non-Markdown pushes, Doppler webhooks and manual applies share one queue. A new pending apply replaces the previous pending apply
- Manual dispatch previews every stack by default. Previews use a separate queue and never advance the comparison base
- Each apply checks out current `main` and finds the newest first-parent commit covered by a successful apply, including `HEAD`
- Git lists paths touched since that commit, including reversions. Nx selects the affected deployment targets
- Deploy tracks Doppler changes separately. A dispatch after the last successful app reconciliation adds every hosted app's configuration to the changed paths, even when another run replaced the dispatch
- Missing history for the current run stops selection. With no successful ancestor, Deploy warns and selects every stack
- Infrastructure applies first because hosted apps read its secrets. A failed infrastructure update stops app deployment
- Google workload identity uses environment `deploy`. Pulumi records stack operations in the job summary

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
- [Apple toolchain action](../.github/actions/apple-toolchain/action.yml) selects Xcode, records its SDK build, and installs Metal when missing
- Deploy can read the Nx task cache. Release uses its own builds and can reuse artifacts from earlier attempts of the same run
- Run native, browser, Blender, and Rhino suites through `nx test` and `nx test-host` in the environment each suite declares

## [04]-[MAINTENANCE]

`nx upgrade` moves third-party action pins and the `platform` flake input. The Nix environment action uses the Forge revision in `flake.lock`.
