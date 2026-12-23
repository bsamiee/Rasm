---
name: storage
description: "Use when measuring, freeing, or moving data on the Mac, cloud drives, VPS machines, guests, or Docker engines, covering APFS clones, duplicates, litter, and transfers"
argument-hint: "[analyze|clean] [targets] [threshold]"
---

# [TOOL_STORAGE]

Arguments `$ARGUMENTS` name a mode, targets, and a threshold in any order, each told by its form, and the request supplies values they lack:
- Mode: `analyze` measures and proposes, `clean` also frees, `analyze` when absent
- Targets: local paths, cloud remotes, and hosts, this Mac when absent
- Threshold: smallest folder row of cloud and machine listings (`2G`), 1 GiB when absent

Cloud, host, and transfer targets take their reference in place of [STEPS], read before a first `ssh`, `docker`, or `rclone` call and again after compaction.

[REFERENCES]:
- [01]-[CLOUD](references/cloud.md): Cloud drives and rclone remotes with their versions, trash, and duplicates
- [02]-[MACHINES](references/machines.md): Hosts, CI runners, cache stores, and Docker engines
- [03]-[TRANSFER](references/transfer.md): Copies and moves between disks, hosts, guests, and cloud drives

[SCRIPTS]:
- [01]-[USAGE](scripts/usage.py): Measures a local path by [01] and clones duplicates with `--clone` by [03]

Use `tool:processes` for processes, sockets, locks, and temp folders whose producer can still run.

Volume reads run as Claude Code loads this skill, and any other host sends each line as its own parallel call first:
- Purgeable bytes are important-usage capacity minus available capacity
- Snapshots keep blocks of deleted files until thinned, and each process `lsof +L1` names keeps them until it quits
- `df` available blocks are the baseline of every clean, as `du` counts each clone and misses what a clone keeps

```!
diskutil apfs list -plist | plutil -convert json -o - - | jq -c '.Containers[] | {container: .ContainerReference, free: .CapacityFree, volumes: [.Volumes[] | {name: .Name, roles: .Roles, used: .CapacityInUse}]}'
diskutil apfs listSnapshots -plist /System/Volumes/Data | plutil -convert json -o - - | jq -c '.Snapshots[] | {SnapshotName, Purgeable}'
osascript -l JavaScript -e 'ObjC.import("Foundation"); JSON.stringify(ObjC.deepUnwrap($.NSURL.fileURLWithPath("/System/Volumes/Data").resourceValuesForKeysError($(["NSURLVolumeAvailableCapacityKey", "NSURLVolumeAvailableCapacityForImportantUsageKey"]), null)))'
df --libxo json -k /System/Volumes/Data | jq '.["storage-system-information"].filesystem[0]["available-blocks"]'
sudo -n lsof -nP +c 0 +L1 -F pctDsi | jq -sRr '[split("\np")[] | split("\n") | {pid: (.[0] | ltrimstr("p")), cmd: .[1][1:]} + ("\n" + (.[2:] | join("\n")) | split("\nf")[1:][] | split("\n")[1:] | map({key: .[:1], value: .[1:]}) | from_entries) | select(.t == "REG")] | unique_by(.D + ":" + .i) | group_by(.pid)[] | "\(map(.s | tonumber) | add) \(.[0].cmd) \(.[0].pid)"' | sort -rn | head -20
```

[STEPS]:
1. Measure: the walk and every [03] dry run of a store found go out as parallel calls in one message, each walk alone in the background
2. Clean: mode `clean` frees [03] items one at a time, as concurrent cleans and volumes of one container draw on the same free space
3. Report: the form below stands alone, each row naming its path, bytes, and freeing call

```text
storage <mode> <targets>
  baseline: <df available bytes>
  totals: <allocated>, <physical>, <purgeable> purgeable, <snapshot bytes> snapshots
  gap: <bytes> <holder pid and command, or cause>
safe: <bytes>
  <path> bytes=<n> call=<clean> freed=<df delta in clean mode, or why it stayed>
ruling: <bytes>
  <path> bytes=<n> call=<clean> decides=<what the owner rules>
held:
  <path> bytes=<n> holder=<pid command>
findings:
  <path> bytes=<n> cause=<file:line>
```

## [01]-[WALK]

`scripts/usage.py` walks one local target without writing to it, and one Read of its whole report answers every local question:

```bash
uv run --no-config --locked --script scripts/usage.py <target> [floor] > <scratchpad>/usage-<session>-<target>.txt
```

- Target `/System/Volumes/Data` stands for the whole Mac
- Floor (`4KiB`, `1`) sets the smallest file of `files`, `duplicates`, and `--clone`, 1 MiB when absent
- Absent fields are zero
- `allocated` counts every clone in full and each hard link once at its first path, as `du` does
- `physical` counts each clone stream once, and equals `allocated` where each shared stream holds one walked file
- Clones written after cloning take a stream of their own, so `physical` counts blocks they still share again
- `private` counts bytes that deleting a file or folder alone frees, snapshots aside
- Folders holding every clone of a stream free that stream, and `private` below both counts shows clones outside the target
- `volume` on a volume root states `used` and the gap held by snapshots, refused folders, metadata, and deleted files still open
- `logical` above `allocated` marks a sparse, compressed, or dataless file, which `flags` names
- Dataless files keep their content in the cloud through a walk
- Folders rank by bytes past their largest subfolder and files by `allocated`, 40 rows each
- Items below the cut take a walk of their own folder
- Duplicates match by size, then hash, across clone streams, and copies sharing a `stream` number are clones
- `EACCES` paths take the `rerun` call printed on their line
- `EPERM` paths sit under SIP or TCC, which lifts for the process `ps -o ppid=,comm=` shows at the top of the shell's parent chain
- TCC reads Full Disk Access of that harness launcher, never of its app bundle
- Run `uv sync --no-config --locked --script scripts/usage.py` after a uv cache clean, which deletes the script's environment

## [02]-[LITTER]

Walk `litter` rows rank folders by empty files, empty folders, and broken links, which free no space. Other litter takes these reads:
- Untracked files -> `git -C <repo> ls-files --others --exclude-standard --directory`, minus folders the owner keeps
- Temporary files -> `czkawka_cli temp -d <folder>... -C <out.json>` over `~/Downloads`, `~/Desktop`, and `~/Documents`
- Stale files -> walk rows of installers, archives, and disk images with old modification dates
- User stores -> `~/Library/{Caches,Logs,Developer}`, `~/.Trash`, `~/.cache`, `$TMPDIR`, and `$(getconf DARWIN_USER_CACHE_DIR)`
- System stores -> CoreSpotlight metadata, symbolication cache, `~/Library/Logs/DiagnosticReports`, and `.fseventsd`
- Agent stores -> every harness home (`~/.claude`, `~/.codex`, `~/.gemini`) and folders harnesses open per task under `~/Documents`
- History stores -> shell history databases, and any store that captures tool output
- Repository strays -> `git worktree list`, build folders at a root, scattered `__pycache__`, folders with no tracked file
- Home folders -> `xdg-ninja` names each dot-folder's producer, `npm` reading a lowercase variable alone and `sudo` keeping `HOME`
- Caches outside their owner -> default locations filled by a shell without the tool's variable or under an inherited `XDG_*_HOME`
- Removed tools -> VM homes, old package stores, `.obsolete` editor extensions, plugin versions no install manifest names
- App state -> recovery files, heap dumps, `workspaceStorage`, index caches of deleted sources, `.diag` and `.hang` reports
- Probe leftovers -> LaunchServices registrations, keychain items, and privacy rows of deleted apps
- Preference domains -> `open -g` with a redirected `HOME` still writes them to the real one
- Old installs -> language runtimes, harness builds, macOS installers, receipts (`pkgutil --pkgs`), and services of removed apps

## [03]-[CLEAN]

Mode `clean` frees what [01] and [02] found, each item in this order:
1. Owner: a project's clean target, else its tool's prune, else deletion, previewed by a dry run or walk rows
2. Holders: `lsof -nP <path>` for locks, logs, and temporary files and `pgrep -afl <tool>` for tool processes, each a `held` row
3. Age: `fd -H -I . <dir> -X stat -f '%m %N' | sort -n | tail -3` prints a tree's newest changes before its deletion

Retention is zero, so older generations, profiles, backups, and `.previous` copies go. Facts below hold for every item:
- Clean commands can ignore an unknown option and delete at once, so a dry run counts once the tool's help lists its flag
- Compilers (`swift-frontend`, `clang`) hold per-user caches (`$(getconf DARWIN_USER_CACHE_DIR)/clang/ModuleCache`) while any runs
- Caches of tools in use fill again, so freed bytes count only for content no later run writes back
- Recurring growth takes a `findings` row at the setting or line that causes it
- Limits enter a config where the tool's own default leaves growth unbounded and `git log -S '<setting>'` shows no earlier removal

[PROJECTS]:
- Outputs and caches -> project clean from its root, once peer sessions end
- Cleans that remove build inputs (analyzer binaries, configure replies) -> a reinstall before the next build or upgrade
- Copies a tool writes on each run (a package clone per project) -> a `findings` row naming the line that writes them
- Git history -> `git reflog expire --expire=now --all`, then `git gc --prune=now`
- Git worktrees -> every tree of `git worktree list`, harness homes included, goes with its dev-shell profile after a day unchanged
- Git LFS files -> `git -C <repo> lfs dedup --test` previews clones that `git lfs dedup` writes
- Git LFS objects -> `git lfs prune --dry-run --verify-remote` previews removals in a repository and each submodule
- Tool state under `.git/<tool>` -> deletion where `command -v <tool>` fails and no file of `.git/hooks` names it

Worktrees count as unchanged when `fd` prints nothing outside `.git` and ignored folders:

```bash
fd -H -t f --changed-within 24h -E .git . "${tree}"
git worktree remove --force "${tree}" && git branch -D "${branch}" && git worktree prune
```

[AGENTS]:
- Harness retention settings (`cleanupPeriodDays`) -> shortest value, as a harness sweeps its own records at start
- Transcripts, session archives, and logs -> `fd -H -t f --changed-before 24h -E memory . <folder> -X rm` per folder
- Settings, sign-ins, `memory/` folders, and live databases of a harness home -> stay
- Task, scratch, and generated media folders -> whole folders go after a day unchanged, compile output included
- Finished files in a task folder with no copy of equal size and hash elsewhere -> a `ruling` row

[PACKAGES]:
- `uv` -> `uv cache prune` in each shell for the cache `uv cache dir` names, `uv cache clean --cache-dir <dir>` for one no shell names
- `pnpm` -> `pnpm store prune`
- Model caches -> `uvx --from huggingface_hub hf cache prune --dry-run`
- Swift packages -> `swift package clean`
- .NET -> `dotnet nuget locals all --clear`, `dotnet clean file-based-apps --days <days>`, `dotnet dev-certs https --clean`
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
- DerivedData -> folders with an `info.plist` `WorkspacePath` that no longer exists go
- DerivedData folders without `info.plist` -> leftovers of test workspaces go, shared caches (`*.noindex`) take their own rows
- Module caches -> `ModuleCache.noindex` and `SDKExplicitPrecompiledModules` go once Xcode quits
- `CompilationCache.noindex` -> stays, bounded by Xcode
- Second Xcode -> deletion once `xcode-select -p` names another and `pgrep -af <app path>` prints nothing
- Simulators -> `xcrun simctl delete unavailable`
- Simulator runtimes -> `xcrun simctl runtime delete --dry-run` with `--unusable`, `--outdated`, or `--notUsedSinceDays <days>`

[SYSTEM]:
- Snapshots -> `tmutil thinlocalsnapshots /System/Volumes/Data <bytes> 4` for Time Machine, OS update snapshots stay
- Symbolication cache -> `sudo rm /System/Library/Caches/com.apple.coresymbolicationd/data`, rebuilt and grown by each crash report
- CoreSpotlight store -> growth comes from an app resubmitting unchanged items, as its journals cap file count and leave bytes unbounded
- Resubmitting app -> `log stream --predicate 'process == "fileproviderd"'` repeats one path, and the app quits first
- `~/Library/Metadata/CoreSpotlight` -> deletion after `corespotlightd` and `spotlightknowledged` end, dot-folders staying unindexed

[FILES]:
- Duplicates projects reference -> `usage.py <target> [floor] --clone` keeps both paths, and deletion takes a `ruling` row
- Other duplicates, empty files and folders, and broken links -> deletion outside `.git`, app libraries, containers, and tool state
- Transferred originals -> deletion once their transfer comparison passes
- Live SQLite databases -> stay, as a non-empty WAL holds committed rows and takes new writes without touching the database file's date
- Rows no current type reads in a live database -> owning code drops them on its next write, `PRAGMA incremental_vacuum` freeing pages
- Home folders and caches outside their owner -> a `findings` row naming the variable or setting that moves each
