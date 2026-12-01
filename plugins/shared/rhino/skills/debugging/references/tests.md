# [RHINO_TESTS]

Covers test processes booting Rhino on its .NET host, `<rhcore>/dotnet/arm64/dotnet`, which LLDB launches with nothing re-signed.

## [01]-[MANAGED]

Managed test sessions run in order:
1. Start one held test process in the background:

```bash
dotnet test --project <tests.csproj> --configuration Debug -- --debug --filter-method '<pattern>'
```

2. Output prints `Waiting for debugger to attach... Process Id: <pid>, Name: dotnet` before Rhino boots
3. `session` attaches to `<pid>` with language `dotnet` and its breakpoints, as `dotnet:debugging` attaches a held test process, then `resume` `wait`
    - Second `Waiting for debugger` line after the attach -> a controller started a child that waits too, as `--report-trx`, `--hangdump`, or `--crashdump` reached its run

## [02]-[NATIVE]

`session` launches Rhino's host under LLDB:

```json
{
    "action": "launch",
    "language": "cpp",
    "program": "<rhcore>/dotnet/arm64/dotnet",
    "args": ["exec", "<tests.dll>", "--filter-method", "<pattern>"],
    "cwd": "<project folder>",
    "env": { "<NAME>": "<value>" },
    "settings": { "initCommands": ["process handle SIGUSR1 -p true -s false -n false"] },
    "functions": [{ "name": "<function>" }],
    "wait_seconds": 120
}
```

- `env` holds each `RuntimeEnvironmentVariable` the test project sets, as a direct run reads no MSBuild item
- `initCommands` pass `SIGUSR1` before any target exists, as CoreCLR suspends threads with it and each signal otherwise stops the run
- Launch refuses a line breakpoint whose source is newer than `program` with `stale build`, and Rhino's host predates every source
- Line breakpoints join through `breakpoints` once a launch with `"stop_on_entry":true` answers its first stop
- `--debug` stays off a native run, as the test platform waits for a managed debugger alone
- `evaluate` `{"context":"repl","expression":"bt"}` names the native frames a stop reads as `external, no source`
