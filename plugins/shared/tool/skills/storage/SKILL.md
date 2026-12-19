---
name: storage
description: "Use when measuring, freeing, or moving data on the Mac, cloud drives, VPS machines, guests, or Docker engines, covering APFS clones, duplicates, litter, and transfers"
argument-hint: "[analyze|clean] [targets] [threshold]"
---

# [TOOL_STORAGE]

Arguments `$ARGUMENTS` name a mode (`analyze` by default, or `clean`), targets, and a threshold in any order, each told by its form, and the request supplies values they lack:
- Targets: paths by [01] and [02], cloud remotes by `references/cloud.md`, and hosts by `references/machines.md`. Default target is the Mac
- Threshold: a size (`2G`) cutting folder rows of cloud and machine listings, 1 GiB when absent

Read the matching reference first and follow its steps in place of [STEPS]. Read it again after compaction. For a host or VM, read [02] before calling `ssh` or `docker`. The Mac's default Docker socket can start the Linux builder.

[REFERENCES]:
- [01]-[CLOUD](references/cloud.md): Cloud drives and rclone remotes with their versions, trash, and duplicates
- [02]-[MACHINES](references/machines.md): VPS hosts and their rclone SFTP remotes, runners, cache stores, Docker engines, the Mac's Linux builder and Colima VMs
- [03]-[TRANSFER](references/transfer.md): Copies and moves between Mac disks, VPS machines, guests, and cloud drives

[SCRIPTS]:
- [01]-[USAGE](scripts/usage.py): Measures a local path by [01] and clones duplicates with `--clone` by [03]

Use `tool:processes` for processes, sockets, locks, and temp folders whose producer can still run.

Volume reads run as Claude Code loads this skill, and a Read of this file sends each line as its own parallel call first. Purgeable bytes are important-usage capacity minus available capacity, snapshots keep the blocks of deleted files until thinned and the processes `lsof +L1` names until each quits, and `df` available blocks are the baseline of every clean, as `du` counts each clone and misses what a clone keeps:

```!
diskutil apfs list -plist | plutil -convert json -o - - | jq -c '.Containers[] | {container: .ContainerReference, free: .CapacityFree, volumes: [.Volumes[] | {name: .Name, roles: .Roles, used: .CapacityInUse}]}'
diskutil apfs listSnapshots -plist /System/Volumes/Data | plutil -convert json -o - - | jq -c '.Snapshots[] | {SnapshotName, Purgeable}'
osascript -l JavaScript -e 'ObjC.import("Foundation"); JSON.stringify(ObjC.deepUnwrap($.NSURL.fileURLWithPath("/System/Volumes/Data").resourceValuesForKeysError($(["NSURLVolumeAvailableCapacityKey", "NSURLVolumeAvailableCapacityForImportantUsageKey"]), null)))'
df --libxo json -k /System/Volumes/Data | jq '.["storage-system-information"].filesystem[0]["available-blocks"]'
sudo -n lsof -nP +c 0 +L1 -F pctDsi | jq -sRr '[split("\np")[] | split("\n") | {pid: (.[0] | ltrimstr("p")), cmd: .[1][1:]} + ("\n" + (.[2:] | join("\n")) | split("\nf")[1:][] | split("\n")[1:] | map({key: .[:1], value: .[1:]}) | from_entries) | select(.t == "REG")] | unique_by(.D + ":" + .i) | group_by(.pid)[] | "\(map(.s | tonumber) | add) \(.[0].cmd) \(.[0].pid)"' | sort -rn | head -20
```

[STEPS]:
1. Measure: the walk and every [03] dry run whose store a read names go out as parallel calls in one message, each walk alone in the background
2. Clean: mode `clean` alone, each item found by [03] run one at a time, its row holding the `df` delta against the baseline or why it stayed, as concurrent cleans and volumes of one container (the Nix store beside Data) draw on the same free space
3. Report: the form below alone, no prose lead-in or process note, each row naming its path, bytes, and the call that frees them

```text
storage <mode> <targets>
  baseline: <df available bytes>
  totals: <allocated>, <physical>, <purgeable> purgeable, <snapshot bytes> snapshots
  gap: <bytes> <holder pid and command, or cause>
safe: <bytes>
  <path> bytes=<n> call=<clean> freed=<df delta in clean mode>
ruling: <bytes>
  <path> bytes=<n> call=<clean> decides=<what the owner rules>
held:
  <path> bytes=<n> holder=<pid command>
findings:
  <path> bytes=<n> cause=<file:line>
```

## [01]-[WALK]

`scripts/usage.py` walks a local target once and writes nothing, and its report, read whole in one Read, answers every local question, `/System/Volumes/Data` standing for the whole Mac. Its environment sits in the uv cache, so a uv cache clean deletes it until `uv sync --locked --script scripts/usage.py` restores it, and a `sudo` walk runs the interpreter `uv python find --script scripts/usage.py` names:

```bash
uv run --locked --script scripts/usage.py <target> [floor] > <scratchpad>/usage-<session>-<target>.txt
```

- Floor (`4KiB`, `1`) sets the smallest file the `files` and `duplicates` rows and `--clone` take, 1 MiB when absent, and an absent field is zero
- `allocated` counts every clone in full and each hard link once at its first path, the figure `du` gives
- `physical` counts each clone stream once, and a clone written after cloning takes a stream of its own, counting the blocks it still shares again
- `physical` equals `allocated` when each shared stream holds one walked file
- `private` below both counts blocks shared with clones outside the target
- `volume` on a volume root states `used` and the gap that snapshots, refused folders, metadata, and deleted files still open hold
- `private` counts bytes deleting a file or folder alone frees, a folder holding every clone of a stream freeing that stream, snapshots aside
- `logical` above `allocated` marks a sparse, compressed, or dataless file, `flags` names which, and the walk leaves dataless content in the cloud
- Folders rank by bytes past their largest subfolder. Files rank by `allocated`. Both show 40 rows
- Rerun the walk on a listed folder to inspect items below the cut
- Duplicates compare files by size, then hash, across clone streams, copies sharing a `stream` number being clones
- Refused `EACCES` paths take the `rerun` call of their line, `EPERM` ones sit under SIP, or under TCC, whose Full Disk Access lifts them only when granted to the responsible process, the harness launcher at the top of the shell's `ps -o ppid=,comm=` chain in place of its app bundle

## [02]-[LITTER]

Walk `litter` rows rank folders by empty files, empty folders, and broken links, which free no space, beside these reads:
- Untracked files -> `git -C <repo> ls-files --others --exclude-standard --directory`, minus folders the owner keeps
- Temporary files -> `czkawka_cli temp -d <folder>... -C <out.json>` over `~/Downloads`, `~/Desktop`, and `~/Documents`
- Stale files -> walk rows of installers, archives, and disk images with old modification dates
- Stores -> `~/Library/{Caches,Logs,Developer}`, `~/.Trash`, `~/.cache`, `$TMPDIR`, `$(getconf DARWIN_USER_CACHE_DIR)`, and tool caches
- Agent and history stores -> harness transcripts and logs (`~/.claude`, `~/.codex`, `~/.gemini`), shell history databases, `.fseventsd`
- System stores -> `~/Library/Metadata/CoreSpotlight`, `/System/Library/Caches/com.apple.coresymbolicationd/data`, `~/Library/Logs/DiagnosticReports`
- Repository strays -> `git worktree list`, root build folders (`.build`, `vcpkg_installed`), scattered `__pycache__`, folders with no tracked file
- Home folders -> `xdg-ninja` names each dot-folder's producer (npm reading a lowercase variable alone, `sudo` keeping `HOME`)
- Caches outside their owner -> `~/.nuget/packages` from a `dotnet` without `NUGET_PACKAGES`, caches under an inherited `XDG_*_HOME`
- Removed tools -> VM homes, old package stores, `.obsolete` editor extensions, plugin cache versions no install manifest names
- App state -> recovery files, heap dumps, `workspaceStorage`, index caches of deleted sources, `.diag` and `.hang` reports
- Probe leftovers -> LaunchServices registrations, keychain items, privacy rows, and preference domains `open -g` writes with `HOME` redirected
- Old installs -> uv Pythons, .NET runtimes, JDKs, harness builds, macOS installers, receipts (`pkgutil --pkgs`), services of removed apps

## [03]-[CLEAN]

Mode `clean` frees what [01] and [02] found, each item in this order:
1. Owner: a project's clean target, else the tool's prune, else deletion, previewed by its dry run or the item's walk rows
2. Holders: `lsof -nP <path>` names holders of locks, logs, and temporary files, and `pgrep -afl <tool>` running tool processes, each a `held` row, every compiler (`swift-frontend`, `clang`) holding shared per-user caches such as `$(getconf DARWIN_USER_CACHE_DIR)/clang/ModuleCache`
3. Age: `fd -H -I . <dir> -X stat -f '%m %N' | sort -n | tail -3` prints the newest changes in a tree before its deletion

Dry runs count once the tool is known to honor them, as a clean executor ignoring an unknown option or `--dry-run` emptied a workspace root. Retention is zero: older generations, profiles, backups, and `.previous` copies go.

Cases:
- Project outputs and caches -> the project clean from its root, once peer sessions end and `machines.md` [03] shows the project's VM idle
- `uv` -> `uv cache prune` in each shell for the cache `uv cache dir` names, `uv cache clean --cache-dir <dir>` for one no shell names
- Nix store under a deploy tool -> that tool's clean, its dry run first (`<deploy tool> clean --dry`), as the tool owns retention
- Nix generations -> `nh clean all --keep 1 --optimise` and `nix profile wipe-history` per profile, as `switch` retires the system one alone
- Nix GC roots -> `nix-store --gc --print-roots` names scratch and `result` links keeping builds alive, `--print-dead` what a GC frees
- Package and model caches -> `pnpm store prune` and `uvx --from huggingface_hub hf cache prune --dry-run`
- Tool caches -> `swift package clean`, `xcodebuild clean`, `dotnet nuget locals all --clear`, `dotnet clean file-based-apps --days <days>`, `vitest --clearCache`
- Tool installs -> `pulumi plugin rm`, `uv python uninstall`, `dotnet dev-certs https --clean`
- Cargo caches -> `cargo clean -n` and `cargo -Zgc clean gc -n --max-download-age=<age>`
- Transferred originals -> deletion once the `references/transfer.md` comparison passes
- Rust toolchains -> Check `rust-toolchain.toml` in each checkout. `rustup toolchain list -v` inventories Rustup installations
- Unused Rust toolchains -> `rustup toolchain uninstall <toolchain>` with its `~/.dylint_drivers/<toolchain>` folder
- Homebrew cache -> `brew cleanup -n -s --prune=all` previews cleanup, and a pruned nightly cask downloads again on its next update
- Homebrew formulae -> `brew bundle --force-cleanup` removes each one no Brewfile names, and dropped App Store apps go to the Trash
- Cask installer packages -> `.pkg` files under `$(brew --caskroom)/<cask>/<version>` deleted, as a `pkg` cask keeps its installer staged after install and uninstalls by receipt, except a cask whose `uninstall` stanza (`brew info --json=v2 --cask <cask>`) runs a staged `script`
- Git history -> `git reflog expire --expire=now --all`, then `git gc --prune=now`
- Git worktrees -> every tree of each repository's `git worktree list`, harness homes included, whose files outside `.git` and caches show no change in 24 hours (`fd -H -t f --changed-within 24h -E .cache -E .artifacts . <path>` printing nothing) goes by `git worktree remove --force <path>`, `git branch -D <branch>`, and its dev-shell profile, then `git worktree prune`
- Agent transcripts -> files older than 24 hours in each harness's transcript folders (Claude `projects/<project>/`, Codex `sessions/`, Antigravity `conversations/` and `brain/`) go by `fd -t f --changed-before 24h -E memory . <folder> -X rm`, `memory/` folders staying, as shell history threads keep every transcript and Claude's `cleanupPeriodDays` of 1 sweeps its own
- Git LFS -> Preview file clones with `git -C <repo> lfs dedup --test` before `git lfs dedup`
- Git LFS objects -> Preview removals with `git lfs prune --dry-run --verify-remote` in the repository and each submodule
- Tool state under `.git` (`.git/<tool>`) -> deletion where `command -v <tool>` fails and no `.git/hooks` file names it
- Xcode DerivedData -> Remove folders whose `info.plist` `WorkspacePath` is gone
- DerivedData folders with no `info.plist` (`CompilationCache.noindex`, `ModuleCache.noindex`) -> shared caches, and test workspaces leave the rest
- Second Xcode -> deletion once `xcode-select -p` names another and `pgrep -af <app path>` prints nothing
- Xcode module cache -> Clean `ModuleCache.noindex` and `SDKExplicitPrecompiledModules` once Xcode quits. Keep the bounded compilation cache
- Simulators -> `xcrun simctl delete unavailable`
- Simulator runtimes -> Preview `xcrun simctl runtime delete --dry-run` with `--unusable`, `--outdated`, or `--notUsedSinceDays <days>`
- Snapshots -> `tmutil thinlocalsnapshots /System/Volumes/Data <bytes> 4` for Time Machine, OS update snapshots stay
- Symbolication cache -> `sudo rm` of the single `coresymbolicationd/data` file, which the daemon rebuilds and each crash or spindump report grows
- CoreSpotlight store -> its journals cap file count alone, so a donor resubmitting unchanged items (`log stream --predicate 'process == "fileproviderd"'` repeating one path) quits first, then `corespotlightd` and `spotlightknowledged` die and the store goes, the file index already skipping dot-folders
- Copies a tool writes again on its next run (a package clone per project) -> a `findings` row naming the line that writes each copy
- Duplicates with project references -> Use `usage.py <target> [floor] --clone` to keep both paths. Deletion requires a ruling
- Other duplicates, empty files and folders, broken links -> deletion outside `.git`, app libraries and containers, and tool state
- Live SQLite databases and non-empty WAL files -> stay, as modification time measures freshness and a WAL holds committed rows
- Rows of a retired type in a live database -> deletion on a persisting read, then `PRAGMA incremental_vacuum`
- Clean removing a build graph's inputs (analyzer binaries, configure replies) -> a reinstall before the next upgrade
- Store growing fast (shell history capturing tool output) -> a `findings` row at its writer, and the store's own size check
- Home folders and caches outside their owner -> a `findings` row naming the variable or setting that moves each
