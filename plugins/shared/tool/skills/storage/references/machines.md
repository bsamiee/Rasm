# [MACHINES]

## [01]-[INVENTORY]

Start with the local machine. Reconcile deployment and VPS inventories, configured builders and runners, SSH hosts and tailnet peers. Resolve aliases with `ssh -G <host>` and count each configured machine once. Mark unreachable hosts and unmeasured mounts explicitly.

- Match each host's roles to its running services, jobs and mounts. Workstations can run remote builds while serving local sessions
- List running and stopped guests with the hypervisor. Map each Docker context and builder to its engine, including remote endpoints
- Map guest disks, snapshots and suspended memory to host files. Count their allocated bytes once and inspect guest usage separately
- Trace container writes to bind mounts, volumes or writable layers. Identify what survives a restart, replacement or guest shutdown
- Read machine settings for disks and retention, infrastructure definitions for services and storage, and workflows for runner cleanup

## [02]-[FILESYSTEMS]

Use the APFS walk on macOS. On Linux, including NixOS, inspect mounts locally or over SSH. Walk each persistent filesystem once, excluding duplicate bind mounts. Running `du -x` on `/` skips separate home, store and data volumes.

```bash
findmnt -o TARGET,SOURCE,FSTYPE,OPTIONS
df -B1 --output=source,fstype,target,size,used,avail
sudo -n du -x -a -B1 --threshold=<threshold> <mount>
sudo -n lsof -nP +aL1 <mount>
```

When `df` exceeds `du`, reconcile the same filesystem in bytes.
- Check walk errors and files hidden under mounts. Count open unlinked files once per device and inode until the last holder exits
- On XFS, compare `xfs_info <mount>` with `xfs_spaceman -c 'freesp -g -s' <mount>` for free blocks per allocation group
- Use `xfs_io -r -c 'fsmap -m' <mount>` to identify allocation group metadata where available. Free counts alone leave the cause open
- Compare provider metrics by daily average and peak. On thin disks, provider usage can lag filesystem changes until trim

## [03]-[JOBS]

Trace work from the submitting host to the machine that runs it.
- Match active deployments and CI runs to `Runner.Worker` processes, build jobs, checkout locks and engine clients
- Read the cleanup commands each deployment invokes on each target. Wait for affected jobs before running the deployment
- Resolve `DOCKER_HOST` and `DOCKER_CONTEXT` before `docker system df -v`, `docker ps -a` and `docker buildx du` on each engine and builder
- Keep images a job pulled until it finishes, even when no container has started
- Locate `DockerRootDir` with `docker info` and account for any separate containerd store

## [04]-[RETENTION]

Use the policy of the service that owns each store.

[RUNNERS]:
- Work folder `<runner>/_work` -> stays where each registration deletes it before its one job
- Ignored files persisting between jobs -> inspect the workflow's checkout and cleanup settings
- Tool caches -> compare actual eviction with the tool's retention settings
- Cargo build folder -> its size reported, as no setting bounds it and `cargo clean` makes the next build start from nothing
- Runner folders `_diag`, `bin.*`, and `externals.*` -> stay, as the runner prunes each itself

[DOCKER]:
- Dangling images -> preview with `docker image ls -f dangling=true` before `docker image prune`. Shared layers reduce savings
- Tagged images -> use `docker image rm <ref>` only for images no stack or fixture needs
- `until=<age>` filters -> compare the build date with the cutoff. Recently pulled images can qualify
- Build cache -> compare usage with the builder's own GC policy. Keep registered builders and their state volumes between jobs
- Stopped containers -> inspect stack ownership and writable data before removing each retired container
- Detached volumes -> match `docker volume ls -f dangling=true` to service definitions. Unmounted volumes can hold persistent data
- Container logs -> stay under the journald or `local` driver, `local` logs going with each container

[STORES]:
- Object store under an expiry rule -> stays, as each object goes at the first UTC midnight past the rule's age
- Objects older than that age -> a lifecycle fault
- Store peak -> daily bytes times rule age in days plus one, from `find <bucket> -type f -printf '%TY-%Tm-%Td %s\n'` summed by date
- Binary cache objects -> its server's collection policy and its bucket's lifecycle rule
- Journals -> compare `journalctl --disk-usage` with active and archived files under `/var/log/journal` and `/run/log/journal`
- Extra journal directories -> compare their IDs and namespaces with `/etc/machine-id` and boot history before classifying them
- Changing IDs on persistent disks -> trace ephemeral `/etc` mounts and persist a unique machine ID per installation
- Core dumps -> compare `coredumpctl list` with `systemd-coredump` retention
- Backups that copy a cache -> identify regenerable paths for exclusion at the source

[GITHUB]:
- Actions caches -> stay, as GitHub evicts past the repository limit by last access
- Retired cache keys, and exact keys a lock change left behind -> `gh cache delete <key>`, as each holds part of that limit
- Tags, releases, packages, deployments, runs, and artifacts nothing reads -> deletion, releases before their tags
