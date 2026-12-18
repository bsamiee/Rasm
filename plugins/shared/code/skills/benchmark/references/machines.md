# [MACHINES]

Timing compares builds through one machine, and machine state moves results by more than most changes do.

## [01]-[CAUSES]

Results moving with no code change take the first cause their evidence fits:

| [INDEX] | [EVIDENCE]                                | [CAUSE]                              | [CONTROL]                                       |
| :-----: | :---------------------------------------- | :----------------------------------- | :---------------------------------------------- |
|  [01]   | Pair of levels, apart by core speed ratio | Efficiency cores                     | Priority class, slow-core samples refused       |
|  [02]   | Slower over minutes                       | Heat or power limit                  | Fixed clock, shorter session, cooled start      |
|  [03]   | Fast first seconds                        | Boost clock                          | Boost off, or warm until level                  |
|  [04]   | All cases slower alike                    | Background work, battery, power mode | Host read before the session, session discarded |
|  [05]   | Whole process faster or slower            | Address, link, or environment layout | Rounds over processes and rebuilt binaries      |
|  [06]   | One case changed by edits elsewhere       | Code or loop alignment               | Instruction count equal, shift judged as layout |
|  [07]   | Slower once another case runs first       | Heap, predictor, or JIT profile      | Process per case                                |
|  [08]   | Long pauses in few samples                | Interrupts, page faults, paging      | Idle core, memory touched in setup              |

## [02]-[CORES]

- Pinning a process to a core removes migration where a system offers it, and systems without it choose a core by thread priority class
- Thread class is set on the thread doing work, as pools and dispatch queues assign their own
- Sibling hardware threads share caches and execution units, so a sibling left busy halves a core in part
- Parallel cases leave cores for system and runner, as a worker on each core measures the scheduler
- Memory on a far socket costs more, so threads and their data start on one node
- Load average counts waiting work over minutes, and shows a busy machine late and a quiet one later, where per-process CPU share shows it now

## [03]-[CLOCK]

- Timers advance in steps from under one to tens of nanoseconds by platform, and reading one costs about as much, so both are measured on the host
- Timestamp counters tick at a fixed reference rate on current processors, apart from a core's real clock
- Clock policy that scales with load charges short samples for ramp-up, so a fixed frequency or continuous load precedes the series
- Vector width and parallel width lower the clock for neighbors and for code that follows
- Battery power, low-power modes, and lid or display state change limits with no message

## [04]-[COUNTERS]

Hardware counters explain a time shift and serve as metrics where a host exposes them:
- Events past the number of counters rotate through them and come back as scaled estimates, so a group fits its hardware
- Instruction counts repeat within a fraction of a percent, and vary through system calls, interrupts, spin waits, and run-time dispatch
- Dispatch reads processor features, so counts from different hosts compare only under equal features
- Process counters include runtime threads, and a thread-scoped group leaves them out
- Counter reads cost a system call or a serializing instruction, and an empty region gives the part to subtract
- Virtual machines can report zero or nothing, meaning unavailable

| [INDEX] | [TIME] | [INSTRUCTIONS] | [READING]                                         |
| :-----: | :----- | :------------- | :------------------------------------------------ |
|  [01]   | Up     | Up             | More work: algorithm, inlining, or added checks   |
|  [02]   | Up     | Level          | Stalls: cache, branch, layout, or clock           |
|  [03]   | Level  | Up             | Work hidden in spare width, paid on a loaded core |
|  [04]   | Down   | Up             | Vector or parallel gain, or prediction improved   |

## [05]-[SESSIONS]

- Fixed reference operations timed before, between, and after rounds show host drift, which invalidates a session in place of scaling it
- Machines index, scan, and sync for a while after a start or update, and a session waits until per-process load is gone
- Page cache state is part of a case: warmed by reading inputs, or cold through dropped caches or fresh files
- Network and disk cases name their device, as encryption, snapshots, and full disks change it over weeks
- Shared runners move between processor models from job to job, so even paired time stays inside one job
