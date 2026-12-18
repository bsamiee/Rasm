# [TRZ3023]

Forwarding method, call the target directly.

Every link follows the bound implementation. Recursion through another forwarding member prevents the recommendation.

Members accessible to a friend assembly stay.

## [01]-[REPORTS]

```csharp
internal static class Angles {
    internal static double Clamp(double value, double low, double high) => Math.Clamp(value, low, high);
}

internal static class Turns {
    internal static double Unit(double value) => Angles.Clamp(value, 0, 1);
}
```

## [02]-[KEEPS]

```csharp
internal static class Angles {
    internal static double Clamp(double value) => Math.Clamp(value, 0, Math.Tau);

    internal static void Log(string text, [CallerMemberName] string caller = "") => Trace.WriteLine(text, caller);
}
```
