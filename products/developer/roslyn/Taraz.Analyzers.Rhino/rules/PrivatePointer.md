# [TRZ2039]

Private RhinoCommon name bound where a public member exists, call the public member.

## [01]-[REPORTS]

```csharp
[UnsafeAccessor(UnsafeAccessorKind.Method)]
private static extern nint ConstPointer(GeometryBase geometry);
```

## [02]-[KEEPS]

```csharp
[UnsafeAccessor(UnsafeAccessorKind.Method)]
private static extern nint ConstPointer(DisplayModeDescription mode);

[UnsafeAccessor(UnsafeAccessorKind.Field)]
private static extern ref int RuntimeSerialNumber(RenderContent content);
```
