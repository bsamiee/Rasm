# [TNETS0005]

Suppresses `RCS1242` on an `in` parameter required by an external contract.

Methods implementing an external contract must keep each parameter's reference kind. Suppression applies only at the same parameter position as the external `in` parameter.

## [01]-[SUPPRESSES]

Implementations of a referenced assembly's `ICallback.Invoke(in int value)` must preserve `in`.

```csharp
internal sealed class Callback : ICallback {
    public void Invoke(in int value) => Console.WriteLine(value);
}
```

## [02]-[KEEPS]

Independent methods control their signatures.

```csharp
internal static void Print(in int value) => Console.WriteLine(value);
```
