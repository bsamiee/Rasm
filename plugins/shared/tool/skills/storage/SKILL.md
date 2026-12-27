---
name: storage
description: "Use when measuring, freeing, or moving data across machines and cloud drives, covering shared storage, caches, duplicates, and transfers"
argument-hint: "[analyze|clean] [targets] [threshold]"
---

# [TOOL_STORAGE]

Read the mode, targets and listing threshold from the request or `$ARGUMENTS` in any order.
- Default to `analyze` for read-only measurements and proposals. Only `clean` frees space within the requested scope
- Honor named paths, hosts, cloud remotes and exclusions. For an open-ended machine audit, inspect every configured host
- Thresholds limit folder listings on hosts and cloud drives (default 1 GiB). Keep smaller files in totals

[REFERENCES]:
- [01]-[CLOUD](references/cloud.md): Cloud drives and rclone remotes with their versions, trash, and duplicates
- [02]-[MACHINES](references/machines.md): Discover every host and inspect workstations, builders, VPS hosts, guests and containers
- [03]-[TRANSFER](references/transfer.md): Copies and moves between disks, hosts, guests, and cloud drives

[SCRIPTS]:
- [01]-[USAGE](scripts/usage.py): Estimate APFS space and find or clone duplicate files

Use `tool:processes` for file holders, locks, sockets and temporary files.

[MEASUREMENT]:
- Record used and available bytes per filesystem or quota before cleanup. Measure each change separately on the same storage
- Show baseline, net change and remaining space in GB (10^9 bytes) and GiB (2^30 bytes). Compare the target in its stated unit
- For an ambiguous target, show both shortfalls. Distinguish the lowest usage from later writes and cache rebuilds
- For each path, distinguish estimated savings from measured changes and name the action, holder or decision left to the owner
- Read installed help before a dry run. Tools can ignore unknown flags and delete files or write caches before failing

## [01]-[APFS]

Subtract free bytes from container capacity for total usage. Volumes in a container share free space. Compare each walk with its own volume and use the change in container free bytes for net savings. On the startup data volume, list snapshots and subtract available capacity from capacity for important usage to estimate purgeable bytes.

```bash
diskutil apfs list
diskutil apfs listSnapshots -plist /System/Volumes/Data | plutil -convert json -o - - | jq -c '.Snapshots[] | {SnapshotName, Purgeable}'
osascript -l JavaScript -e 'ObjC.import("Foundation"); JSON.stringify(ObjC.deepUnwrap($.NSURL.fileURLWithPath("/System/Volumes/Data").resourceValuesForKeysError($(["NSURLVolumeAvailableCapacityKey", "NSURLVolumeAvailableCapacityForImportantUsageKey"]), null)))'
/bin/df -k /System/Volumes/Data
sudo -n lsof -nP +aL1 /System/Volumes/Data
```

Walk `/System/Volumes/Data` for startup data and each nested mount separately. Keep the report outside the target when possible.

```bash
uv run --no-config --locked --script scripts/usage.py <target> [floor] > <scratchpad>/usage-<session>-<target>.txt
```

Read the walk as estimates. Zero fields disappear and byte values round for display.
- Floor (default 1 MiB) selects files for `files`, `duplicates` and `--clone`. Folder totals include smaller files
- Files rank by `allocated` and folders by allocation outside their largest child. Walk a subtree for entries below the cutoff
- `allocated` counts each hard-linked file once and each clone in full, as `du` does
- `physical` counts a clone stream once. Modified clones can retain shared blocks across streams and inflate this estimate
- Folder `private` estimates what removing that tree alone releases. Fully shared streams count only inside a tree with every reference
- Count a shared block once when its last link or clone goes. Retained paths, snapshots and open files can keep it allocated
- Estimate the next group's marginal savings as `reclaim(A ∪ B) − reclaim(A)` for prior paths `A` and new paths `B`. Flag unknown sharing
- `logical` above `allocated` can indicate sparse, compressed or dataless files. The walk leaves dataless content in the cloud
- Duplicates match by size, hash, bytes and resource fork across streams. Stream numbers apply within one group
- `volume` reports used bytes and the gap from `physical`. Account for metadata, snapshots, refused paths and open deleted files
- `EACCES` -> use the printed `rerun` command
- `EPERM` -> trace the responsible launcher with `ps -o ppid=,comm=`. Full Disk Access covers TCC restrictions and leaves SIP in force
- Run `uv sync --no-config --locked --script scripts/usage.py` after a uv cache clean, which deletes the script's environment

## [02]-[LITTER]

Use `litter` counts to find empty files, empty folders and broken links. Trace other candidates to their producers.
- Untracked files -> `git -C <repo> ls-files --others --exclude-standard --directory`, minus folders the owner keeps
- Temporary files -> `czkawka_cli temp -d <folder>... -C <out.json>` over `~/Downloads`, `~/Desktop`, and `~/Documents`
- Stale files -> walk rows of installers, archives, and disk images with old modification dates
- User stores -> `~/Library/{Caches,Logs,Developer}`, `~/.Trash`, `~/.cache`, `$TMPDIR`, and `$(getconf DARWIN_USER_CACHE_DIR)`
- System stores -> Core Spotlight, `.fseventsd`, symbolication data and `DiagnosticReports` under both user and system libraries
- Agent stores -> each agent's home, task folders, transcripts, plugin copies and logs
- History -> trace stored command output and synced shell history to the host and hook recording it
- Repository strays -> `git worktree list`, unexpected build roots, scattered `__pycache__` and folders without tracked files
- Home folders -> `xdg-ninja` identifies producers. Compare `HOME` and `XDG_*_HOME` under the user, service and `sudo`
- Duplicate caches -> compare environment variable defaults in services and project shells with system settings. Keep distinct ABI stores
- Removed tools -> VM homes, old package stores, `.obsolete` editor extensions, plugin versions no install manifest names
- App state -> recovery files, heap dumps, `workspaceStorage`, index caches of deleted sources, `.diag` and `.hang` reports
- Probe leftovers -> LaunchServices registrations, keychain items, and privacy rows of deleted apps
- Preference domains -> `open -g` with a redirected `HOME` still writes them to the real one
- Old installs -> language runtimes, harness builds, macOS installers, receipts (`pkgutil --pkgs`), and services of removed apps

## [03]-[CLEAN]

Use the project's clean target where it owns the paths, the tool's prune command for its stores and direct deletion for unowned residue. Preview affected paths against exclusions, including symlinks, mounts and shared build inputs.

[OWNERS]:
- Before shared cleanup or a deployment that runs cleaners, check local and remote jobs, open files and locks on every affected host
- Keep busy stores and locked checkouts intact. Prune stale registrations and delete a store only after its last root and user disappear
- Keep the index, `cache` and `cache/terminalOutputs` intact while any root remains. Recreating directories can interrupt writers
- Project shells can mask a vendor binary. Before removal, resolve each app and service command against its own `PATH` or absolute path
- After directory hooks run, inspect `type -a stat ls`. GNU tools can shadow BSD `/usr/bin/stat` and `/bin/ls` and change flag meanings
- Trace recurring growth to writes and configuration history. Fix the producer or its built-in retention policy
- Invalid settings can suspend built-in garbage collection. Compare effective settings with the installed schema and startup logs
- For duplicate stores, align cache paths at the source. For repeated builds, compare cache keys, output hashes and hit rates
- On macOS, inspect clone streams after staging. libuv can fall back to a full copy for `COPYFILE_FICLONE` without using `clonefile(2)`

[PROJECTS]:
- Generated outputs -> restore any build inputs the project clean removes before the next build or update
- Shared compiler caches -> wait for all compiler clients and stop the cache server through its own command before a reset
- Worktrees -> check changes, unique commits, ignored files and the owning session. Let the session release its checkout and profile
- Unused clean checkout -> `git worktree remove <path>`, then `git worktree prune` for missing checkouts
- Git history -> use the repository's retention policy for reflogs and unreachable objects
- Git LFS files -> `git -C <repo> lfs dedup --test` previews clones that `git lfs dedup` writes
- Git LFS objects -> `git lfs prune --dry-run --verify-remote` previews removals in a repository and each submodule
- Tool state under `.git/<tool>` -> delete only after retirement of the tool and its hooks

[AGENTS]:
- Transcripts, archives and logs -> use the agent's retention settings and keep active sessions, settings, sign-ins, memory and databases
- Plugin copies -> compare installed sources with cached revisions. Local directory sources can replace repeated downloads per commit
- Task folders -> delete abandoned scratch and compile output. Retain unique deliverables for the owner's decision

[PACKAGES]:
- `uv` -> `uv cache prune` in each shell for the cache `uv cache dir` names, `uv cache clean --cache-dir <dir>` for one no shell names
- `pnpm` -> `pnpm store prune`
- Model caches -> `uvx --from huggingface_hub hf cache prune --dry-run`
- SwiftPM -> `swift package` probes can create `.build/` even outside a package. Use `swift package clean` only at the owning package
- .NET -> `dotnet nuget locals all --clear`, `dotnet clean file-based-apps --days <days>`
- Vitest -> `vitest --clearCache`
- Superseded installs -> `pulumi plugin rm`, `uv python uninstall`
- Cargo -> `cargo clean -n`, `cargo -Zgc clean gc -n --max-download-age=<age>`
- Rust toolchains -> `rustup toolchain list -v` rows no checkout's `rust-toolchain.toml` names go by `rustup toolchain uninstall <toolchain>`
- Dylint drivers -> `~/.dylint_drivers/<toolchain>` goes with its toolchain
- Nix generations -> `nh clean all --keep 1 --optimise` and `nix profile wipe-history` per profile, as a switch retires the system one alone
- Nix store under a deploy tool -> that tool's clean, its dry run first, as it owns retention
- Nix GC roots -> `nix-store --gc --print-roots` names scratch and `result` links keeping builds, `--print-dead` what a GC frees
- Homebrew cache -> `brew cleanup -n -s --prune=all` previews, and a pruned nightly cask downloads again on its next update
- Homebrew formulae -> `brew bundle --force-cleanup` removes each one no Brewfile names, App Store apps going to the Trash
- Cask installers -> `.pkg` files under `$(brew --caskroom)/<cask>/<version>` go, as a `pkg` cask uninstalls by receipt
- Casks with an `uninstall` stanza running a staged `script` -> `.pkg` stays, `brew info --json=v2 --cask <cask>` printing the stanza

[XCODE]:
- Build products -> `xcodebuild clean`
- DerivedData -> delete abandoned test folders and entries whose `info.plist` names a missing `WorkspacePath`. Treat shared caches separately
- Module caches -> delete `ModuleCache.noindex` and `SDKExplicitPrecompiledModules` after Xcode and its build services exit
- `CompilationCache.noindex` -> correlate growth with build service crashes and cache writes before deciding on a reset
- Extra installations -> inspect `xcode-select -p`, each build's `DEVELOPER_DIR` and processes using the app
- `/System/Library/AssetsV2` -> read SIP flags with `/bin/ls -ldO <asset>`. `mobileassetd` manages assets marked `restricted`
- Match the asset version in Xcode Settings → Components. Leave superseded documentation without a removal action to macOS
- Simulators -> `xcrun simctl delete unavailable`
- Simulator runtimes -> `xcrun simctl runtime delete --dry-run` with `--unusable`, `--outdated`, or `--notUsedSinceDays <days>`

[SYSTEM]:
- Snapshots -> `tmutil thinlocalsnapshots /System/Volumes/Data <bytes> 4` for Time Machine, OS update snapshots stay
- `coresymbolicationd` -> match cache growth to repeated crashes and spindumps. Fix the crashing process before clearing the cache
- CoreSpotlight store -> growth comes from an app resubmitting unchanged items, as its journals cap file count and leave bytes unbounded
- Resubmitting app -> `log stream --predicate 'process == "fileproviderd"'` repeats one path, and the app quits first
- `~/Library/Metadata/CoreSpotlight` -> deletion after `corespotlightd` and `spotlightknowledged` end, dot-folders staying unindexed

[FILES]:
- APFS duplicates -> `usage.py <target> [floor] --clone` replaces single-link copies outside hidden, Library and package folders
- Empty files, folders and broken links -> delete unowned residue outside repositories, app libraries, containers and tool state
- Transferred originals -> delete after the transfer comparison passes

[SQLITE]:
- Use `sqlite3 -readonly <db>` to read `PRAGMA freelist_count`, `PRAGMA page_count` and `PRAGMA page_size` before and after pruning
- Compare free and total pages. Estimate unused bytes as `freelist_count × page_size`. Soft-deleted rows can occupy live pages
- Use `PRAGMA incremental_vacuum` only with `auto_vacuum=INCREMENTAL` and free pages
- Keep the WAL with its database. Committed changes can reach the WAL without changing the main file's modification time
- Before offline `VACUUM`, stop clients and the daemon with its activation source. Allow up to twice the database size in free space
- For systemd user units, stop the activating `.socket` before the `.service` with `systemctl --user`. For launchd, boot out the job
- Compact after all holders release the database and sidecars. Restore the previous activation and service state even on failure
