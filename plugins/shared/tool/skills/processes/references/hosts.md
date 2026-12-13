# [HOSTS]

Linux machines take the `SKILL.md` steps with these reads in place of its load-time reads and [01], run locally or as `ssh <host> '<read>' < /dev/null`, one background call per line, every line in one message:

```bash
uptime; nproc; free -b; cat /proc/pressure/cpu /proc/pressure/memory /proc/pressure/io; ulimit -u
ps -eo pid=,ppid=,pgid=,etimes=,stat=,pcpu=,rss=,args= --sort=-pcpu | head -20
ps -eo stat=,pid=,ppid=,etimes=,comm= | awk '$1 ~ /^[ZDT]/'
systemctl --failed --no-legend --plain; systemctl list-timers --no-pager --no-legend
systemd-cgtop -b -n 1 --depth=2 -m; loginctl list-sessions --no-legend
ss -Htlnp; ss -Hxlp; lsof -nP +L1
```

## [01]-[READINGS]

Readings decide what each number means:
- Pressure `some avg10` above zero marks tasks stalled on that resource over 10 seconds, and `full` marks every runnable task stalled
- `D` is an uninterruptible I/O wait no signal ends before its I/O returns, and `cat /proc/<pid>/stack` names the wait
- Orphans reparent to PID 1 or the nearest subreaper, and a user's orphans sit under `systemd --user` too
- Each service's cgroup holds every process it started, listed by `systemd-cgls -u <unit>`
- `tr '\0' '\n' < /proc/<pid>/environ` names the session that started a detached process
- Sockets under `/tmp` and `$XDG_RUNTIME_DIR` missing from `ss -Hxl` are dead, and `$XDG_RUNTIME_DIR` goes with the user's last session
- `journalctl -k --since '<time>' | rg -i 'fork rejected|out of memory|oom-kill'` names spawn failures and memory kills
- `coredumpctl list --since '<time>'` names crashes, and `sudo -n timeout <s> strace -f -p <pid> -e trace=%file` names file activity
- `systemd-tmpfiles-clean.timer` ages `/tmp` by `tmpfiles.d` rules, and a deleted unit stays loaded until `systemctl daemon-reload`
- `pkill -f` over SSH ends its own remote shell, as that shell's command line holds the pattern
- Docker-published ports bypass `ufw`

## [02]-[ACTIONS]

Each action runs as its own background call:
- Units -> `systemctl stop <unit>`, `systemctl restart <unit>`, or `systemctl --user` for user units, each ending the whole cgroup
- Unit definitions changed -> `systemctl daemon-reload`, run by the agent
- Unit removed -> `systemctl --user disable --now <unit>`, the unit file deleted, then `systemctl --user daemon-reload`
- One process -> `kill -TERM <pid>`, then `kill -KILL <pid>` once `ps -p <pid>` still lists it
- Reboots -> an hour with no CI run and outside the owner's working hours, as a reboot ends every runner job
