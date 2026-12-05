# [RHINO_TESTS]

Covers built test assemblies run by Rhino's .NET host, `<rhcore>/dotnet/arm64/dotnet`. Pass the project's `RuntimeEnvironmentVariable` items in the environment, as running the assembly directly skips MSBuild.

## [01]-[MANAGED]

Managed test sessions run in order:
1. Start the built Debug test assembly with Rhino's host in the background:

```bash
"<rhcore>/dotnet/arm64/dotnet" exec "<tests.dll>" --debug --filter-method '<pattern>'
```

2. Output prints `Waiting for debugger to attach... Process Id: <pid>, Name: dotnet` before Rhino boots
3. `session` `attach` to `<pid>` with language `dotnet` and its breakpoints, then `resume` `wait`
    - Second `Waiting for debugger` after the attach -> attach to the child PID printed on that line
    - `--report-trx`, `--hangdump`, and `--crashdump` can start a test controller and child

`dotnet test` can buffer the child's PID line until after it exits. Running the assembly directly prints the PID while the process waits.

## [02]-[NATIVE]

`session` launches Rhino's host under LLDB with the project folder as `cwd`:

```json
{"action": "launch", "language": "cpp", "program": "<rhcore>/dotnet/arm64/dotnet",
 "args": ["exec", "<tests.dll>", "--filter-method", "<pattern>"], "cwd": "<project folder>",
 "settings": {"initCommands": ["process handle SIGUSR1 -p true -s false -n false"]}}
```

- Pass the project's runtime variables in the launch's `env`
- `initCommands` pass `SIGUSR1` before any target exists, as CoreCLR suspends threads with it and each signal otherwise stops the run
- `--debug` stays off a native run, as the test platform waits for a managed debugger alone
- `repl` `bt` names the native frames a stop lists without a file
