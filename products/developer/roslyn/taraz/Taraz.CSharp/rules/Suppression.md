# [TRZ3120]

Diagnostic suppressed in source, fix the cause.

Attribute constructors identify suppressions even through an alias. Check IDs come from the second parameter regardless of argument order. Trimming diagnostics (`IL` ids) can be suppressed through `UnconditionalSuppressMessage` alone.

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

[UnconditionalSuppressMessage("Trimming", "IL2026", Justification = "Members are preserved by DynamicDependency")]
internal static object? Loaded() => null;
```
