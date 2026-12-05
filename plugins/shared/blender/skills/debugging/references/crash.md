# [CRASH]

Reads of a Blender that hangs or dies, each kept in the run folder. Use `tool:debugging` for system crash reports and symbolication.

## [01]-[HANG]

Hung processes are read in order, each read leaving them running:
1. Confirm `<temp>/blender-debug/<pid>.stacks` exists before `kill -USR1 <pid>`, which writes Python frames without the GIL
2. `sample <pid> 5 -file <run>/sample.txt` -> native frames with Blender's function names, needing no debugger right
    - Missing `.stacks` -> start with `sample`, as an unhandled SIGUSR1 terminates Blender
3. Frames decide:
    - Python frame of the code on the main thread -> `kill -USR2 <pid>`, attach, and `resume` `pause` stops in it
    - `<no Python frame>` on the main thread and `wm_window_events_process` among its native frames -> Blender idles, the fault lies elsewhere
    - `do_wait_suspend` in a Python frame -> a session holds the process, `session` `list` names it
    - Native frames outside the event loop -> [NATIVE](native.md)

## [02]-[DEATH]

Outputs of a process that died, read before another Blender starts and overwrites them:

| [INDEX] | [OUTPUT]      | [WHERE]                                               | [HOLDS]                                               |
| :-----: | :------------ | :---------------------------------------------------- | :---------------------------------------------------- |
|  [01]   | Crash file    | `<stem>.crash.txt`, log line `Writing: <path>`        | Native backtrace, crashed thread's Python frames      |
|  [02]   | Template dump | `<temp>/blender-debug/<pid>.stacks`                   | `Fatal Python error: <signal>`, every thread's frames |
|  [03]   | System report | `~/Library/Logs/DiagnosticReports/Blender-<time>.ips` | Native frames of every thread, signal                 |

- Crash files go to `preferences.filepaths.temporary_directory`, else `<temp>`, and `<stem>` is `blender` for an unsaved file
- Blender writes its crash file on SIGSEGV alone, so an abort leaves the dump and the system report
- Template's fault handler runs first, then Blender's, and a process that dies keeps its `.port` and `.stacks` files
- Blender's handlers delete `bpy.app.tempdir`, so no dump goes there
- `--disable-crash-handler` leaves the signal to a native debugger
