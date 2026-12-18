# [TRZ3017]

Delegate restates a `Func` or `Action`, use the generic delegate.

Referenced runtimes must supply the corresponding delegate arity and support each argument type. Optional parameters change what callers can omit.

Interop marshaling refuses generic delegates, so a delegate stays when a native signature, a field or callback of one, or `Marshal` function pointer conversions take it.

## [01]-[REPORTS]

```csharp
internal delegate int Measure(string value);
```

## [02]-[KEEPS]

```csharp
internal delegate void Exchange(ref int value);

internal delegate int Compare(nint left, nint right);

internal static class Native {
    [DllImport("c")]
    internal static extern void qsort(nint items, nuint count, nuint size, Compare order);
}
```
