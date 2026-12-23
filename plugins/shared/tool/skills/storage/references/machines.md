# [MACHINES]

Hosts and CI runners take these steps, and the clean order of `SKILL.md` holds for them.

[STEPS]:
1. Measure: [02] reads go out as parallel calls in one message, each walk alone in the background
2. Hold: [03] reads run first, and a held item keeps its place with its holder's job, run, or pid
3. Clean: mode `clean` alone, each item by [04], one background call per clean
4. Delta: `df -B1 --output=avail <mount>` before and after each clean, `/` on a host
5. Report: subject `storage <mode> <hosts>`, one `baseline` per host, and rows below that apply

```text
<host>:<item> bytes=<n> owner=<file> result=<proposed | freed | stayed | fault>
growth: <host> <day> used=<bytes>
projection: <item> peak=<bytes> at=<date>
ruling: <file> <field> from=<value> to=<value> effect=<bytes>
```

## [01]-[OWNERS]

Project files state each setting a read meets, and a finding against a setting starts from its file:
- Machine config -> store retention, journals, Docker engine, and host disks
- Infrastructure programs -> container stacks and bucket lifecycles
- Workflow definitions -> what a job keeps, prunes, and caches on its runner

## [02]-[MEASURE]

Hosts take one background call per line, every host and line in one message, and walks run under an idle scope, which yields CPU to other work:

```bash
ssh <host> 'df -B1 --output=source,target,size,used,avail -x tmpfs -x devtmpfs -x overlay; journalctl --disk-usage; ps -C Runner.Worker -o etime=,unit=' < /dev/null
ssh <host> 'docker system df -v; docker ps -a --format "{{.Names}} {{.Status}}"; docker buildx du' < /dev/null
ssh <host> 'lsof -nP +L1 -F pctsn' < /dev/null | jq -sRr '[split("\np")[] | split("\n") | {pid: (.[0] | ltrimstr("p")), cmd: .[1][1:]} + ("\n" + (.[2:] | join("\n")) | split("\nf")[1:][] | split("\n")[1:] | map({key: .[:1], value: .[1:]}) | from_entries) | select(.t == "REG" and (.s | tonumber) >= 1048576 and (.n | startswith("/memfd:") | not))][] | "\(.s) \(.pid) \(.cmd) \(.n)"'
ssh <host> 'systemd-run --scope -q -p CPUWeight=idle timeout 900 du -xah -t <threshold> /' < /dev/null
ssh <host> 'du -sh /nix/store /var/lib/systemd/coredump /var/log; coredumpctl list --no-pager' < /dev/null
```

Readings decide what each number means:
- `docker info --format '{{.DockerRootDir}}'` names the engine's data folder, and a containerd image store sits outside it
- `lsof +L1` rows name processes holding blocks of deleted files, which `df` counts, no walk finds, and an exit frees
- `du -t` lists files and folders past the threshold in one walk, and a listed folder's own walk answers below the cut
- Host sizes come from `du` over SSH, as `rclone size` on an SFTP remote runs slower and counts symlinks as files
- Growth comes from the provider's metrics API, one average and one peak per day, which lag on `nodiscard` mounts until a trim

## [03]-[HOLDERS]

Running work holds a host, and its cleans wait while any of these reads prints a row:
- `Runner.Worker` line of [02] -> engine and checkout cleans wait, as a job reads both for its whole run
- `gh run list -w <deploy workflow> -s in_progress` -> every host clean waits, as its image builds use each engine
- `docker ps -q` on an engine host -> engine cleans wait, and a suite between pull and launch holds its images with no container listed

## [04]-[CASES]

Each item takes its owner's call, and a call with no dry run lists what it removes first.

[RUNNERS]:
- Work folder `<runner>/_work` -> stays where each registration deletes it before its one job
- Checkout keeping ignored files between jobs -> a fault row for the workflow's checkout clean
- Tool cache with its own eviction -> stays under its limit, bytes past it after a job being a fault
- Cargo build folder -> its size reported, as no setting bounds it and `cargo clean` makes the next build start from nothing
- Runner folders `_diag`, `bin.*`, and `externals.*` -> stay, as the runner prunes each itself

[DOCKER]:
- Dangling images -> `docker image prune -f` frees `docker image ls -f dangling=true` sizes alone
- Unused tagged images -> `docker image rm <ref>` for one that no infrastructure program or test suite names
- `docker image prune -a`, `docker system prune -a` -> delete stack and fixture images, which pull again under registry rate limits
- `until=<age>` prune filters -> compare an image's build date in place of its pull date, so old upstream images go at once
- Build cache -> `docker buildx du` for total bytes, `docker builder prune -f --max-used-space <size>` for a cap
- Build cache past the `builder.gc` policy of `daemon.json` -> a `ruling` row for that policy, which covers no image
- `buildx_buildkit_*` containers and their `_state` volumes with no build running -> `docker rm -f` and `docker volume rm` of each
- Stopped containers -> `docker container prune -f` once `docker ps -a -f status=exited` lists no container a stack names
- Anonymous volumes -> size and `CreatedAt` of each `docker volume ls -f dangling=true` row reported, as service volumes can hold data
- Container logs -> stay under the journald or `local` driver, `local` logs going with each container

[STORES]:
- Object store under an expiry rule -> stays, as each object goes at the first UTC midnight past the rule's age
- Objects older than that age -> a lifecycle fault
- Store peak -> daily bytes times rule age in days plus one, from `find <bucket> -type f -printf '%TY-%Tm-%Td %s\n'` summed by date
- Binary cache objects -> its server's collection policy and its bucket's lifecycle rule
- Nix store -> deploy tool's clean, its dry run first, as that tool owns retention
- Journal -> stays under `SystemMaxUse`, `journalctl --disk-usage` past it being a journald fault
- Core dumps -> stay under `systemd-coredump` limits, `coredumpctl list` naming each
- Backups that copy a cache -> a `ruling` row keeping caches out of backups, as each copy multiplies them

[GITHUB]:
- Actions caches -> stay, as GitHub evicts past the repository limit by last access
- Retired cache keys, and exact keys a lock change left behind -> `gh cache delete <key>`, as each holds part of that limit
- Tags, releases, packages, deployments, runs, and artifacts nothing reads -> deletion, releases before their tags
