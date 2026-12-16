# [TRZ3041]

`UnsafeAccessor` names a member its target does not have.

An overload with a different number of type parameters or a by-value return in place of a reference cannot satisfy the accessor.

## [01]-[REPORTS]

```csharp
[UnsafeAccessor(UnsafeAccessorKind.Method, Name = "DoSample")]
internal static extern float Sampled(MersenneTwister source);
```

## [02]-[KEEPS]

```csharp
[UnsafeAccessor(UnsafeAccessorKind.Method, Name = "DoSample")]
internal static extern double Sampled(MersenneTwister source);
```
