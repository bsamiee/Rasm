# [TRZ2039]

Private host name bound where a public member exists, call the public member.

RhinoCommon, Rhino.UI, and Grasshopper 2 are the hosts, and a reflection lookup by name binds a private member as an accessor does.

## [01]-[REPORTS]

```csharp
[UnsafeAccessor(UnsafeAccessorKind.Method)]
private static extern nint ConstPointer(GeometryBase geometry);

static FieldInfo? Identity() => typeof(PlugIn).GetField("m_id", BindingFlags.NonPublic | BindingFlags.Instance);
```

## [02]-[KEEPS]

```csharp
[UnsafeAccessor(UnsafeAccessorKind.Method)]
private static extern nint ConstPointer(DisplayModeDescription mode);

[UnsafeAccessor(UnsafeAccessorKind.Field)]
private static extern ref int RuntimeSerialNumber(RenderContent content);
```
