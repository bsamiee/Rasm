# [TNETS0001]

Suppresses `MA0191` where a signature another assembly declares annotates its result or `out` parameter as never null.

Vendors can annotate a result as never null yet document null as an answer. `!` is then the one form returning it.

## [01]-[SUPPRESSES]

```csharp
NSEvent.AddLocalMonitorForEventsMatchingMask(NSEventMask.KeyDown, pressed => Consumed(pressed) ? null! : pressed);
```

```csharp
internal sealed class Lookup : VendorLookup {
    public override Item Find(string key) => _items.GetValueOrDefault(key)!;
}
```

## [02]-[KEEPS]

```csharp
internal static class Names {
    internal static string Missing() => null!;
    internal static readonly Func<string> Absent = static () => null!;
}
```
