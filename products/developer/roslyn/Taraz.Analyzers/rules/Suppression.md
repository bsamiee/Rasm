# [TRZ3120]

Diagnostic suppressed in source, fix the cause.

## [01]-[REPORTS]

```csharp
#pragma warning disable CS0168

[UnconditionalSuppressMessage("Usage", "CA1000")]
internal sealed class Example;
```

## [02]-[KEEPS]

```csharp
#if false
#pragma warning disable CS0168
#endif
```
