# [HOSTS]

Linux machines take the `SKILL.md` steps with these reads in place of its load-time reads and [01], run locally or as `ssh <host> '<read>' < /dev/null`, one background call per line, every line in one message:

```bash
uptime; nproc; free -b; cat /proc/pressure/cpu /proc/pressure/memory /proc/pressure/io; ulimit -u
ps -eo pid=,ppid=,pgid=,etimes=,stat=,pcpu=,rss=,args= --sort=-pcpu | head -20
ps -eo stat=,pid=,ppid=,etimes=,comm= | awk '$1 ~ /^[ZDT]/'
systemctl --failed --no-legend --plain; systemctl list-timers --no-pager --no-legend
systemd-cgtop -b -n 1 --depth=2 -m; loginctl list-sessions --no-legend
ss -Htlnp; ss -Hxap; lsof -nP +L1
```

## [01]-[READINGS]

Readings decide what each number means:
- Pressure `some avg10` above zero marks tasks stalled on that resource over 10 seconds, and `full` marks every runnable task stalled
- `D` is an uninterruptible I/O wait no signal ends before its I/O returns, and `cat /proc/<pid>/stack` names the wait
- Orphans reparent to PID 1 or the nearest subreaper, and a user's orphans sit under `systemd --user` too
- Each service's cgroup holds every process it started, listed by `systemd-cgls -u <unit>`
- `tr '\0' '\n' < /proc/<pid>/environ` names the session that started a detached process
- For sockets in `/tmp` and `$XDG_RUNTIME_DIR`, match producers in the owning network namespace. Listener lists omit connected sockets
- `journalctl -k --since '<time>' | rg -i 'fork rejected|out of memory|oom-kill'` names spawn failures and memory kills
- `coredumpctl list --since '<time>'` names crashes, and `sudo -n timeout <s> strace -f -p <pid> -e trace=%file` names file activity
- `systemd-tmpfiles --cat-config` shows competing age rules. During aging, `systemd-tmpfiles` skips live sockets listed in `/proc/net/unix`
- `pkill -f` over SSH ends its own remote shell, as that shell's command line holds the pattern
- Docker-published ports bypass `ufw`

## [02]-[ACTIONS]

Each action runs as its own background call:
- Units -> inspect `systemctl show -p TriggeredBy <unit>` before stopping the service. Use `systemctl --user` for user units
- Changed or deleted units -> run `systemctl daemon-reload` in the same manager
- Unit removed -> `systemctl --user disable --now <unit>`, the unit file deleted, then `systemctl --user daemon-reload`
- One process -> `kill -TERM <pid>`, then `kill -KILL <pid>` once `ps -p <pid>` still lists it
- Reboots -> an hour with no CI run and outside the owner's working hours, as a reboot ends every runner job
