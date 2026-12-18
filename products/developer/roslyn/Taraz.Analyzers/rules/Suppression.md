# [TRZ3120]

Diagnostic suppressed in source, fix the cause.

Attribute constructors identify suppressions even through an alias. Check IDs come from the second parameter regardless of argument order.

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
