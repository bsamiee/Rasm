# [TRZ3041]

`UnsafeAccessor` names a member its target does not have.

Overloads with a different type parameter count, or a by-value return in place of a reference, cannot satisfy the accessor. Types named by `UnsafeAccessorType` compare by that name.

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
