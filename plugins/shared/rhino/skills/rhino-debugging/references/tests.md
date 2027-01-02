# [RHINO_TESTS]

Covers built Debug test assemblies run directly by Rhino's .NET host, `<rhcore>/dotnet/arm64/dotnet`, with the project's `RuntimeEnvironmentVariable` items passed in the environment.

`<inspection.json>` is the absolute path of a JSON file holding `{}`, which replaces the project's `testconfig.json` and leaves the TRX and dump extensions off, so Rhino boots in the process the debugger attaches to. Runs without `--config-file` reproduce the suite's run policy.

## [01]-[MANAGED]

Managed test sessions run in order:
1. Start the test assembly in the background, as `dotnet test` can buffer the PID line until its child exits:

```bash
"<rhcore>/dotnet/arm64/dotnet" exec "<tests.dll>" --config-file "<inspection.json>" --debug --filter-method '<pattern>'
```

2. Output prints `Waiting for debugger to attach... Process Id: <pid>, Name: dotnet` before Rhino boots
3. `session` `attach` to `<pid>` with language `dotnet` and its breakpoints, then `resume` `wait`
    - Second `Waiting for debugger` line -> attach to its child PID, as `--report-trx`, `--hangdump`, and `--crashdump` can start one

## [02]-[NATIVE]

`session` launches Rhino's host under LLDB with the project folder as `cwd` and the project's runtime variables in `env`:

```json
{"action": "launch", "language": "cpp", "program": "<rhcore>/dotnet/arm64/dotnet",
 "args": ["exec", "<tests.dll>", "--config-file", "<inspection.json>", "--filter-method", "<pattern>"], "cwd": "<project folder>",
 "settings": {"initCommands": ["process handle SIGUSR1 -p true -s false -n false"]}}
```

- `initCommands` pass `SIGUSR1` before any target exists, as CoreCLR suspends threads with it and each signal otherwise stops the run
- `--debug` belongs to managed runs, as the test platform waits for a managed debugger
- `repl` `bt` names the native frames a stop lists without a file
