# [TRZS0191]

Suppresses `MA0191` on `null!` returned from a handler of a delegate type another assembly declares.

A vendor can annotate a result as never null and still document null as an answer. `null!` is then the one form that returns it.

## [01]-[SUPPRESSES]

```csharp
NSEvent.AddLocalMonitorForEventsMatchingMask(NSEventMask.KeyDown, pressed => Consumed(pressed) ? null! : pressed);
```

## [02]-[KEEPS]

```csharp
internal static class Names {
    internal static string Missing() => null!;
}
```
