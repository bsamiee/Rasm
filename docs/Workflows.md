# [WORKFLOWS]

GitHub Actions applies cloud changes and publishes releases. Run checks and suites through the workspace toolchain on the matching host.

## [01]-[DEPLOY]

[Deploy](../.github/workflows/deploy.yml) applies cloud stacks from `main`.

- Non-Markdown pushes, the daily run and manual applies share one queue. A new pending apply replaces the previous pending apply
- Pushes compare with the latest successful push or scheduled deployment. A missing base or a force push that removed it selects every stack.
- Runs that select no stack end after about a minute, the time the shell and the graph take
- Daily runs apply every stack
- Manual runs select every stack or the projects and patterns they name, fail when nothing matches, and never become the base of a later push
- Daily runs copy new 1Password values to Doppler and GitHub, and restore declared settings changed by hand
- Manual dispatch previews by default. Previews use a separate queue
- Runner labels come from repository variable `CI_RUNNERS`, which the infrastructure stack writes from the pinned Forge plan
- When GitHub retires a label the variable holds, run `nx deploy @rasm/infra` locally
- Infrastructure applies before the apps, which read its outputs. Tailscale repeats a webhook event for 24 hours, so a moved path loses none while its app deploys
- `NX_ENABLED_PLUGINS` limits the graph to the plugins whose tools shell `deploy` holds
- Google workload identity uses environment `deploy`
- Daily runs push and pin the four flake packages generators build for Linux alone, as the Nix cache drops unpinned paths after 30 days
- Cloud previews and applies refresh provider state, and their log links the update in Pulumi Cloud

## [02]-[RELEASE]

Releases use the same sequence on each system. `nx release` versions, commits, tags, pushes and writes the GitHub releases. The tagged projects then attach their archives and publish their packages:

```sh
nx release --projects=<projects> --skip-publish
projects="$(git tag --points-at HEAD --list '*@*' | sed 's/@[^@]*$//' | paste -sd,)"
nx run-many -t attach -c release -p "$projects"
publishers="$(nx show projects --with-target nx-release-publish -p "$projects" --json | jq -r 'join(",")')"
[[ -z "$publishers" ]] || nx release publish -c release --projects="$publishers"
```

- Projects carry the tag `release` where the running system can pack them, so each system versions what it delivers and no other project
- `nx release` versions the dependents of a named project too, which is why delivery reads the tags
- `attach` skips archives whose digest the release holds and fails on another digest under the same name
- `nx-release-publish` skips projects without a tag at `HEAD` and versions the registry holds, and fails where a credential is missing
- Both can run again on the tagged commit

### [02.1]-[LINUX]

[Release](../.github/workflows/release.yml) runs versioning and delivery as two jobs, each on dispatch from `main`:

- Inputs name a version or bump, a prerelease label and project filters. Dry runs print the versions and notes
- Pushes to `main` during versioning refuse the release push before anything is published. Rerun the job, which starts from the new `main`
- Reruns of a failed delivery keep the released commit and its projects
- npm, NuGet, crates.io, PyPI and the Chrome Web Store take workload identity, Blender Extensions and Yak their tokens from environment `release`
- Chromium installs only when a released extension captures store media

### [02.2]-[OTHER_SYSTEMS]

Mac apps, packages holding native Apple code and Unreal plugins release from a machine with their toolchain, signed in to npm, NuGet or Yak where a package goes there. Prefix the second command with `doppler run --config release --` for signing, notarizing and Sparkle feeds.

Quit all running Rhino instances before `nx install <plug-in>`, then reopen Rhino. Rhino saves open toolbars on quit and can overwrite the replacement `.rui`.

## [03]-[RUNNERS]

- Jobs run on GitHub's Linux runners and take tools from their flake shell through Forge's [Nix action](https://github.com/bsamiee/Parametric_Forge/blob/main/.github/actions/nix-env/action.yml)
- Deploy reads and writes the Nx task cache, and Release builds without it
- Run native, browser, Blender, and Rhino suites through `nx test` and `nx test-host` in the environment each suite declares

## [04]-[MAINTENANCE]

Run `nx upgrade rasm` after publishing Forge to advance that input with the other inputs, third-party actions and package catalogs. The target moves the flake lock first and runs each later step in the shell it now locks, so packages Forge builds (`LanguageExt.Core`) reach the catalog and lock files in the same run. Preview with the target's dry-run option.
