# [MACHINES]

Machines are VPS hosts and the Mac's Colima VMs, each running a Docker Engine. Steps here replace `SKILL.md` [STEPS] for them, and its [03] order of owner, then holders, binds every clean.

## [01]-[OWNERS]

Owner files of the project state each setting a read meets, and a finding against one starts from that file:
- Use machine configuration for OS state, journal cap, masked logs and timers, and Docker daemon settings
- Use infrastructure programs for hosts, images, volumes, containers, and cache expiry each stack declares
- Use workflow definitions for what each workflow keeps, prunes, and caches on a runner instance

## [02]-[MEASURE]

Hosts take one background call per line, every host and line in one message, and the walk runs under the idle scope, which yields CPU to runner jobs:

```bash
ssh <host> 'df -B1 --output=source,target,size,used,avail -x tmpfs -x devtmpfs -x overlay; journalctl --disk-usage; ps -C Runner.Worker -o etime=,unit=' < /dev/null
ssh <host> 'docker system df -v; docker ps -a --format "{{.Names}} {{.Status}}"; docker buildx du' < /dev/null
ssh <host> "lsof -nP +L1 | awk 'NR > 1 && \$10 !~ \"^/memfd:\" && \$7 >= 1048576'" < /dev/null
ssh <host> 'systemd-run --scope -q -p CPUWeight=idle timeout 900 du -xah -t <threshold> /' < /dev/null
ssh <host> 'du -sh /var/cache/apt /var/lib/systemd/coredump /var/log ~/.cache/mise; apt-get -s autoremove --purge; coredumpctl list --no-pager; docker image ls -f dangling=true' < /dev/null
hostinger vps vm metrics <id> --date-from <date>T00:00:00Z --date-to <date>T00:00:00Z | jq -r '.disk_space.usage | to_entries | sort_by(.key) | group_by(.key | tonumber | todate[0:10]) | .[] | "\(.[-1].key | tonumber | todate) \(.[-1].value)"'
```

Colima VMs take these reads, `--context` overriding the `DOCKER_HOST` a project environment sets, context `colima` naming profile `default` and `colima-<profile>` each other profile, and `COLIMA_HOME` naming the folder of each set of VMs:

```bash
docker --context colima system df -v
docker --context colima-<profile> system df -v
colima list --json
COLIMA_HOME=<folder> colima list --json
```

Readings decide what each number means:
- Engines store images through the containerd snapshotter, image bytes in `/var/lib/containerd`, volumes and containers in `/var/lib/docker`
- Rows of `lsof +L1` name each process holding a deleted file's blocks, which `df` counts and no walk finds, freed when that process exits
- `du -t` lists files and folders past the threshold in one walk, and a rerun on a listed folder with a lower threshold answers below the cut
- Machine sizes come from `ssh <host> du`, as `rclone size` on its sftp remote runs far slower and counts symlinks as files
- Hostinger disk metrics of the `hostinger vps vm list` id print day-end `used`, the growth read, and lag a clean until the guest agent's daily trim, as root mounts with `nodiscard`
- VM disks sit at `<home>/_lima/_disks/<instance>/datadisk`, a sparse file whose `allocated` bytes the `SKILL.md` [01] walk reports
- Colima data disks mounted with online discard return blocks a prune frees to the Mac's `/System/Volumes/Data` baseline at once, with no `fstrim`
- Discard proof: `colima ssh -p <profile> -- sh -c 'grep -x discard /proc/fs/ext4/$(basename $(findmnt -nvo SOURCE -T /var/lib/docker))/options'`

## [03]-[HOLDERS]

Running work holds a host, and its cleans wait while any of these reads prints a row:
- `Runner.Worker` line of [02] -> engine and checkout cleans wait, as a job reads its checkout and engine for its whole run
- `gh run list -w <deploy workflow> -s in_progress` -> every host clean waits, as its image builds use each engine
- `lsof /var/lib/dpkg/lock-frontend /var/cache/apt/archives/lock` -> `apt-get` cleans wait for the daily unattended upgrade holding them
- `docker --context <context> ps -q` on the Mac -> that Colima VM's cleans wait, as a suite between its pull and its container loses that image

## [04]-[CASES]

Each item takes its owner's call, and a call with no dry run lists what it removes first:
- Runner work folder `<runner>/_work` -> stays where each runner registration deletes it before its one job
- Nx local cache of a checkout -> stays under `nx.json` `maxCacheSize` (`GB` as 1024^3 bytes) by eviction, bytes past it after a job being a fault
- Cargo build folder of a checkout -> report its size, as no setting bounds it and `cargo clean` makes the next build compile from nothing
- Runner folders `_diag`, `bin.*`, and `externals.*` -> stay, as the runner prunes each itself
- Dangling images -> `docker image prune -f`, freeing the `docker image ls -f dangling=true` sizes alone
- Unused tagged images -> `docker image rm <ref>` for one neither an infrastructure program nor a test suite names
- Build cache -> `docker builder prune -f --max-used-space <size>`, freeing the `docker buildx du` total past `<size>`, as `RECLAIMABLE` counts records it keeps
- Containers `buildx_buildkit_*` and their `_state` volumes with no deploy running -> `docker rm -f` and `docker volume rm` of each
- Stopped containers -> `docker container prune -f` once `docker ps -a -f status=exited` lists no service container a stack names
- Anonymous volumes -> a `ruling` row per `docker volume ls -f dangling=true` volume with its size and `CreatedAt`, as an image's unnamed `VOLUME` holds service data
- Object store volume under an S3 lifecycle rule -> stays, as the store expires each object after the rule's age, rounded up to the next UTC midnight
- Objects older than that age in the per-day sums of the store peak walk -> report the lifecycle fault
- Store peak -> `projection` row of age + 1 write-days times daily bytes, `find <bucket> -type f -printf '%TY-%Tm-%Td %s\n'` summing each day in one walk
- Journal -> stays under `SystemMaxUse`, and `journalctl --disk-usage` past it is a journald fault to report
- Container logs -> stay under the journald or `local` log driver, `local` logs going with each container
- Core dumps -> stay under `systemd-coredump` limits, `coredumpctl list` naming each
- `mise` download caches (`~/.cache/mise`, a runner's `MISE_CACHE_DIR`) -> `mise cache clear`, and `MISE_CACHE_DIR=<folder> mise cache clear` for the second
- Package cache -> `sudo apt-get clean`, and `apt-get -s autoremove --purge` previews unused packages and kernels before `apt-get autoremove --purge`
- Actions caches -> stay, as GitHub evicts past the repository limit by last access, and `gh cache delete <key>` removes a retired key
- Colima VM a project environment names -> the project's clean, else the cases above with `docker --context colima-<profile>`
- Default Colima VM -> the dangling image, build cache, and anonymous volume cases above with `docker --context colima`, as no project owns it

Calls `docker image prune -a` and `docker system prune -a` stay out of every host case, as stack images return only through a deploy's pull, and fixture images through Docker Hub pulls under its rate limit.

## [05]-[STEPS]

1. Measure: [02] reads go out as parallel calls in one message, each walk alone in the background
2. Hold: [03] reads run first, and a held item keeps its place with the holder's job, run, or pid
3. Clean: mode `clean` alone, each item by [04], one background call per clean, never chained
4. Delta: `df -B1 --output=avail <mount>` before and after each clean, `/` on a host, `/var/lib/docker` through `colima ssh -p <profile> --` in a VM
5. Report: subject `storage <mode> <hosts>`, a `baseline` per host, rows `<host>:<item> bytes=<n> owner=<file> result=<proposed | freed | stayed | fault>`
6. Rows: `growth: <host> <day> used=<bytes>`, `projection: <item> peak=<bytes> at=<date>`, `ruling: <file> <field> from=<value> to=<value> effect=<bytes>`
