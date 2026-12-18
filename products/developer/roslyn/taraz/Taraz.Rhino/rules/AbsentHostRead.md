# [TRZ2055]

Read Rhino's native state after `HostUtils.RunningInRhino` returns true. That property calls the native library once and returns false when the call fails, as in a test run or a command-line tool. `RhinoApp.IsOnMainThread`, `RhinoApp.IsRunningHeadless`, and the other properties that enter the library throw there.

Findings cover bodies that test `RunningInRhino` themselves, as the test states that the body also runs outside Rhino. A test passed to an assertion and a read inside a `try` with a `catch` are not reported.

## [01]-[REPORTS]

```csharp
static bool RunsInline() => RhinoApp.IsOnMainThread || !HostUtils.RunningInRhino;
```

## [02]-[KEEPS]

```csharp
static bool RunsInline() => !HostUtils.RunningInRhino || RhinoApp.IsOnMainThread;
```
