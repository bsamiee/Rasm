# [TRZ3120]

Diagnostic suppressed in source, fix the cause.

The attribute constructor identifies suppressions even through an alias. The second parameter supplies the check ID regardless of argument order.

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
