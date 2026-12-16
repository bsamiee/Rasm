# [TRZ3017]

Delegate restates a `Func` or `Action`, use the generic delegate.

The referenced runtime must supply the corresponding delegate arity and support each argument type. An optional parameter changes what callers may omit.

## [01]-[REPORTS]

```csharp
internal delegate int Measure(string value);
```

## [02]-[KEEPS]

```csharp
internal delegate void Exchange(ref int value);
```
