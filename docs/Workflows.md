# [WORKFLOWS]

GitHub Actions applies cloud changes and publishes releases. Run checks and suites through the workspace toolchain on the matching host.

## [01]-[DEPLOY]

[Deploy](../.github/workflows/deploy.yml) applies cloud stacks from `main`.

- Non-Markdown pushes, the daily run and manual applies share one queue. A new pending apply replaces the previous pending apply
- Pushes compare with the latest successful push or scheduled deployment. A missing base or a force push that removed it selects every stack
- Runs that select no stack end after about a minute, the time the shell and the graph take
- Stacks are selected by the files their program imports, the package versions it reads and the Forge pin, which holds its inventory
- Scheduled and manual runs apply every stack. Only successful pushes and scheduled runs set the next comparison base
- Daily runs copy new 1Password values to Doppler and GitHub, and restore declared settings changed by hand
- Use `nx dry-run <project>` for a local preview
- Runner labels come from repository variable `CI_RUNNERS`, which the infrastructure stack writes from the pinned Forge plan
- When GitHub retires a label the variable holds, run `nx deploy @rasm/infra` locally
- Infrastructure deploys first. If that step fails, apps still deploy using the outputs of the last successful run
- Tailscale repeats a webhook event for 24 hours, so a path that moves loses none while its app deploys
- `NX_ENABLED_PLUGINS` limits the graph to the plugins whose tools shell `deploy` holds
- Google workload identity uses environment `deploy`
- Daily runs push and pin flake package `generators`, which links the fonts of every shell and each package code generation builds on Linux
- Pins keep it in the Nix cache, which drops every other path after 30 days
- Cloud previews and applies refresh provider state, and their log links the update in Pulumi Cloud

## [02]-[RELEASE]

Run `gh workflow run release.yml` to start [Release](../.github/workflows/release.yml) from `main`. Dispatch publishes changes immediately. Ordinary pushes deploy cloud changes and leave package versions alone.

1. On macOS, Nx reads the full project graph, including Apple apps, native libraries and Rhino plug-ins
2. Conventional commits and dependent projects determine versions. A project that packs the output of another follows its version through `packs` of its version options, as Nx passes over the implicit edges between them. Nx pushes the commit and tags together and writes GitHub releases
3. Tags on the new commit select delivery jobs. A run without a version commit publishes nothing, and a rerun of the version job delivers the tags at the tip of `main`
4. Each job checks out that commit. Projects naming `systems` get a job on each, where they make its part. Wheels, Blender archives and programs of crates name the keys of `CI_RUNNERS`, processor included, and C++ packages the platforms of their presets. Windows has no Nix, so the jobs that build its native libraries pack the C++ archives too, and a job on Linux attaches them. Other projects sharing a publisher run together on Linux, or on macOS when a member packs there alone
5. `attach` uploads archives to GitHub. Projects without archives keep their release notes
6. `nx-release-publish` sends the selected packages to their registries and store listings. Each channel can finish independently

When a delivery needs material pictures, four Linux jobs split the catalog by taking every fourth look from different starting points. Each job starts with the last unexpired `native-pictures` artifact on `main`. The generator keeps a picture and its measurement when the picture exists and the digest of the design and sources matches. Without an earlier artifact the jobs form the whole catalog.

Each job sends its index and only the WebP files it names. One job joins the indexes and folders into `native-pictures`. Delivery jobs get it with the native libraries. CMake copies the result from `PICTURE_ROOT` to the preset folder that `rasm-material-pictures` and `Rasm.Materials` pack. Local packs leave `PICTURE_ROOT` unset and form their own pictures on the processor.

Rerun a failed delivery job to keep its commit and versions. Before uploading any signed packages, the job saves them as an artifact of that run. A retry restores the original signatures and timestamps. GitHub and Sparkle receive the same disk images. Matching GitHub assets and published files are skipped. A different digest under an existing asset name stops attachment, so NuGet, CPack, Blender and Yak archives hold fixed dates. If `main` moves before Nx pushes, dispatch again from the new tip.

Crates that list target triples in `releaseTriples` of `[package.metadata.nx]` attach each of their programs as `<program>-<triple>`. Each system builds its own triples. Linux on x86-64 also builds those of Windows, with the cross-compilers of shell `windows`. `navgan run -- flakenv exec --dev-shell release -- nx build <project> -c <triple>` builds one of them. These programs hold no symbols. Those of Linux link the C library statically, so they start on machines without Nix.

Projects release independently, except packages that hold parts of one interface. Only `feat`, `fix` and breaking commits raise a version, so members released apart could meet with different headers. A fixed group of `.config/nx.json` therefore releases them together:
- C++ packages install the headers they take from others, so two of them in one prefix write the same files. `@rasm/nx-cpp` tags each release project with the names of the shared packages at the base of its dependencies. Group `rasm-shading` selects both `rasm-outcomes` and `rasm-parameters`
- .NET packages that bind one native library refuse a library built from other headers. `@rasm/nx-dotnet` tags release projects with the name of a native library more than one of them binds, and their group selects that tag
- Name a group after the package holding what its members share, so its tag keeps the form `<project>@<version>`
- When `nx conformance:check` reports a library tag no group selects, include it in the group of the projects that carry it, or start a group if they have none. Exclude the tag from `independent`. Release reads members from tags alone
- Version jobs write one GitHub release per group from the commits of its members, and each member attaches its archives to it
- Delivery jobs publish with `--projects`, which Nx takes for a group when it names every member
- `updateDependents` of a group is `auto`, as Nx otherwise publishes each project depending on it in the same job
- Preview a release on macOS, as Linux gives no version settings to a member it cannot pack

### [02.1]-[PUBLISHERS]

GitHub environment `release` accepts `main`. Configure each publisher for the repository and workflow file `release.yml`.

- NuGet policy `Rasm release` belongs to `bsamiee` and allows new packages and versions from `bsamiee/Rasm`
- `NuGet/login` exchanges GitHub identity for a one-hour key after packing. NuGet reads it from the publishing step alone
- Trusted publishers of npm enable direct publishing, which pnpm uses. PyPI accepts a pending publisher for a new project
- New crates need a first `cargo publish` before their trusted publisher on crates.io can push updates
- Chrome takes a Google access token. Use `nx deploy <project>` to create a store listing and commit its item ID before release
- A Rhino plug-in lists the native libraries it ships through its project references in `packs`. For a plug-in that supports both systems, Windows builds the DLLs for each processor before the Mac packs both Yak archives
- Blender Extensions and Yak read tokens from Doppler through GitHub
- A fresh signed delivery selects the newest Xcode, installs its Metal toolchain if missing and imports Apple Development and Developer ID certificates. A retry with a saved archive skips those steps
- macOS runners notarize apps and publish their configured Sparkle feeds
- Unreal plug-ins need an installed engine and a host project. Nx packs a Fab archive per engine on that host

### [02.2]-[INSTALLATION]

Quit all running Rhino instances before `nx install <plug-in>`, then reopen Rhino. Rhino saves open toolbars on quit and can overwrite the replacement `.rui`.

## [03]-[RUNNERS]

- Jobs run on GitHub's Linux and macOS runners, where Forge's `nix-env` action installs Nix
- `defaults.run.shell` runs each step in the workflow's flake shell, and its template opens with `bash`, the shell Arbitre hands to ShellCheck
- Deploy reads and writes the Nx task cache, and Release builds without it
- Run native, browser, Blender, and Rhino suites through `nx test` and `nx test-host` in the environment each suite declares

## [04]-[MAINTENANCE]

Run `nx upgrade rasm` after publishing Forge to advance that input with the other inputs, third-party actions and package catalogs. The target moves the flake lock first and runs each later step in the shell it now locks, so packages Forge builds (`LanguageExt.Core`) reach the catalog and lock files in the same run. Preview with the target's dry-run option.

To move Forge alone, run these commands in one change. Both workflows and `actions.lock` hold the revision `flake.lock` states, and an updated lock leaves them on the old one:

```sh
nix flake update platform
node products/developer/nx/workspace/follow-lock.ts .github/workflows/*.yml
gh-actions-lock --no-narrow --no-interactive
```

Keep the Rust overlay revision that supplies the nightly in `rust-toolchain.toml` when a platform update selects an older overlay. Compare `LanguageExt.Core` in `Directory.Packages.props` with the version under `.cache/nuget-local/languageext.core`. Restores fail when the catalog names a version the new feed lacks.
