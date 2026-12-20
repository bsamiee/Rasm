# [TNETS0005]

Roslynator's `RCS1242` recommends removing an unnecessary `in` modifier. A method implementing an external contract must keep the parameter's reference kind. The suppression applies only at the same parameter position as the external `in` parameter.

## [01]-[SUPPRESSES]

An implementation of a referenced assembly's `ICallback.Invoke(in int value)` must preserve `in`.

```csharp
internal sealed class Callback : ICallback {
    public void Invoke(in int value) => Console.WriteLine(value);
}
```

## [02]-[KEEPS]

An independent method controls its signature.

```csharp
internal static void Print(in int value) => Console.WriteLine(value);
```
