# [MACHINES]

Measure VPS hosts, CI runners, the Mac's Linux builder, and Colima VMs. The `SKILL.md` owner and holder order binds every clean below.

[STEPS]:
1. Measure: [02] reads go out as parallel calls in one message, each walk alone in the background
2. Hold: [03] reads run first, and a held item keeps its place with the holder's job, run, or pid
3. Clean: mode `clean` alone, each item by [04], one background call per clean
4. Delta: `df -B1 --output=avail <mount>` before and after each clean, `/` on a host, `/nix` on the Linux builder, `/var/lib/docker` through `colima ssh -p <profile> --` on Colima
5. Report: subject `storage <mode> <hosts>`, one `baseline` per host, and the rows below that apply

```text
<host>:<item> bytes=<n> owner=<file> result=<proposed | freed | stayed | fault>
growth: <host> <day> used=<bytes>
projection: <item> peak=<bytes> at=<date>
ruling: <file> <field> from=<value> to=<value> effect=<bytes>
```

## [01]-[OWNERS]

Owner files of the project state each setting a read meets, and a finding against one starts from that file:
- Use the machine config's host and service modules for NixOS, Nix retention, journals, Docker, and host storage
- Use Pulumi for local container stack definitions and cloud bucket lifecycles
- Use workflow definitions for what each workflow keeps, prunes, and caches on a runner instance

## [02]-[MEASURE]

Hosts take one background call per line, every host and line in one message, and the walk runs under the idle scope, which yields CPU to runner jobs:

```bash
ssh <host> 'df -B1 --output=source,target,size,used,avail -x tmpfs -x devtmpfs -x overlay; journalctl --disk-usage; ps -C Runner.Worker -o etime=,unit=' < /dev/null
ssh <host> 'docker system df -v; docker ps -a --format "{{.Names}} {{.Status}}"; docker buildx du' < /dev/null
ssh <host> 'lsof -nP +L1 -F pctsn' < /dev/null | jq -sRr '[split("\np")[] | split("\n") | {pid: (.[0] | ltrimstr("p")), cmd: .[1][1:]} + ("\n" + (.[2:] | join("\n")) | split("\nf")[1:][] | split("\n")[1:] | map({key: .[:1], value: .[1:]}) | from_entries) | select(.t == "REG" and (.s | tonumber) >= 1048576 and (.n | startswith("/memfd:") | not))][] | "\(.s) \(.pid) \(.cmd) \(.n)"'
ssh <host> 'systemd-run --scope -q -p CPUWeight=idle timeout 900 du -xah -t <threshold> /' < /dev/null
ssh <host> 'du -sh /nix/store /var/lib/systemd/coredump /var/log; coredumpctl list --no-pager' < /dev/null
hostinger vps vm metrics <id> --period 6months --jq '.points[] | "\(.timestamp | todate) \(.disk.used_max)"'
```

For the Mac's Linux builder, measure the disk image on the Mac first. Read its path from the launch job's working directory and `vzvm.json`. The raw image can grow, and lowering the configured size leaves an existing disk unchanged. Compare allocated bytes on the Mac with guest usage only when the task needs the guest. Either call below can boot it.

```bash
ssh linux-builder 'df -B1 --output=source,target,size,used,avail /nix' < /dev/null
docker -H unix:///var/run/docker.sock system df -v
```

Use `-H unix:///var/run/docker.sock` for every builder Docker call, including [03] and [04]. The relay reaches the guest regardless of a shell's selected engine. The builder stores Docker data at `/nix/var/lib/docker` and trims the guest filesystem on its own schedule.

Colima VMs take these reads. `COLIMA_HOME` names the folder of each set of VMs (`~/.colima` when unset), and `<engine>` below stands for `-H unix://<COLIMA_HOME>/<profile>/docker.sock`. That socket reaches a running VM under any `DOCKER_HOST`, while a `colima` or `colima-<profile>` context exists only under the template's `autoActivate`:

```bash
COLIMA_HOME=<folder> colima list --json
docker -H "unix://${COLIMA_HOME:-${HOME}/.colima}/<profile>/docker.sock" system df -v
```

Readings decide what each number means:
- `docker <engine> info --format '{{.DockerRootDir}}'` names the engine's data directory. With the containerd snapshotter, account for its separate image store
- Rows of `lsof +L1` name each process holding a deleted file's blocks, which `df` counts and no walk finds, freed when that process exits
- `du -t` lists files and folders past the threshold in one walk, and a rerun on a listed folder with a lower threshold answers below the cut
- Machine sizes come from `ssh <host> du`, as `rclone size` on its sftp remote runs far slower and counts symlinks as files
- Hostinger metrics at `--period 6months` hold one point per day with average and peak disk bytes, which on `nodiscard` mounts lag until a trim
- Colima data disks sit at `<home>/_lima/_disks/<instance>/datadisk`, a sparse file whose `allocated` bytes the `SKILL.md` [01] walk reports
- Colima data disks mounted with online discard return blocks a prune frees to the Mac's `/System/Volumes/Data` baseline at once, with no `fstrim`
- Discard proof: `colima ssh -p <profile> -- sh -c 'grep -x discard /proc/fs/ext4/$(basename $(findmnt -nvo SOURCE -T /var/lib/docker))/options'`

## [03]-[HOLDERS]

Running work holds a host, and its cleans wait while any of these reads prints a row:
- `Runner.Worker` line of [02] -> engine and checkout cleans wait, as a job reads its checkout and engine for its whole run
- `gh run list -w <deploy workflow> -s in_progress` -> every host clean waits, as its image builds use each engine
- `docker <engine> ps -q` on the selected VM -> its cleans wait while containers run. A suite between pull and launch also holds its images, even with an empty container list

## [04]-[CASES]

Each item takes its owner's call, and a call with no dry run lists what it removes first:
- Runner work folder `<runner>/_work` -> stays where each runner registration deletes it before its one job
- Runner checkout keeping ignored files between jobs -> a fault row for the workflow's checkout clean
- Nx local cache of a checkout -> stays under `nx.json` `maxCacheSize` (`GB` as 1024^3 bytes) by eviction, bytes past it after a job being a fault
- Cargo build folder of a checkout -> report its size, as no setting bounds it and `cargo clean` makes the next build compile from nothing
- Runner folders `_diag`, `bin.*`, and `externals.*` -> stay, as the runner prunes each itself
- Dangling images -> `docker image prune -f`, freeing the `docker image ls -f dangling=true` sizes alone
- Unused tagged images -> `docker image rm <ref>` for one neither an infrastructure program nor a test suite names
- Build cache -> Use `docker buildx du` for total bytes and `docker builder prune -f --max-used-space <size>` for the cap
- Build cache past the engine's `builder.gc` policy in `daemon.json` -> a `ruling` row for that policy, as engines run no image GC
- Containers `buildx_buildkit_*` and their `_state` volumes with no deploy running -> `docker rm -f` and `docker volume rm` of each
- Stopped containers -> `docker container prune -f` once `docker ps -a -f status=exited` lists no service container a stack names
- Anonymous volumes -> Report size and `CreatedAt` for each `docker volume ls -f dangling=true` result. Service volumes can hold data
- Object store volume under an S3 lifecycle rule -> stays, as the store expires each object after the rule's age, rounded up to the next UTC midnight
- Objects older than that age in the per-day sums of the store peak walk -> report the lifecycle fault
- Store peak -> Multiply daily bytes by age in days plus one
- Daily bytes -> Group output of `find <bucket> -type f -printf '%TY-%Tm-%Td %s\n'` by date and sum file sizes
- Journal -> stays under `SystemMaxUse`, and `journalctl --disk-usage` past it is a journald fault to report
- Container logs -> stay under the journald or `local` log driver, `local` logs going with each container
- Core dumps -> stay under `systemd-coredump` limits, `coredumpctl list` naming each
- Nix store -> the host deploy tool's clean dry run (`<deploy tool> clean --dry`) on the NixOS host, as that tool owns retention
- Niks3 cache objects -> Use the configured Niks3 collection policy. Inspect R2 expiry through its owning bucket lifecycle
- Actions caches -> stay, as GitHub evicts past the repository limit by last access, and `gh cache delete <key>` removes a retired key
- Actions caches an exact-key restore misses after a lock change -> `gh cache delete <key>` for each dead key holding the limit
- GitHub tags, releases, packages, deployments, runs, and artifacts nothing reads -> deletion, releases before their tags
- Backups copying a cache -> a `ruling` row keeping caches out of backups, as each copy multiplies the cache
- Colima VM a project environment names -> the project's clean, else the cases above with `docker <engine>`
- Default Colima VM -> the dangling image, build cache, and anonymous volume cases above on profile `default`, as no project owns it
- Unused volumes and agent-pulled images on a Mac Colima VM -> `docker volume prune --all --force` and `docker image rm <ref>` once `ps -q` is empty
- Colima folder at `~/.colima` or `~/.config/colima` beside the configured `COLIMA_HOME` -> deletion, as a run without that variable made it

VPS hosts take the dangling and named-image cases above in place of `docker image prune -a` and `docker system prune -a`, as stack images return only through a deploy's pull, and fixture images through Docker Hub pulls under its rate limit.
