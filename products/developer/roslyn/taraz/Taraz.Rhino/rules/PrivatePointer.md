# [TRZ2039]

Use the public Rhino member when it supplies the same operation, pointer, or value as a private host binding. The diagnostic identifies that member.

Rhino's const and non-const pointer APIs have different contracts. A writable reference to a private field likewise has behavior beyond reading its value. The rule reports reflection when it reads the value through the private binding. Metadata lookup alone remains available.

## [01]-[REPORTS]

```csharp
[UnsafeAccessor(UnsafeAccessorKind.Method)]
private static extern nint ConstPointer(GeometryBase geometry);
```

Use `Interop.NativeGeometryConstPointer`.

```csharp
static Guid Identity(PlugIn plugin)
    => (Guid)typeof(PlugIn).GetField("m_id", BindingFlags.NonPublic | BindingFlags.Instance)!.GetValue(plugin)!;
```

Use `PlugIn.Id`.

## [02]-[KEEPS]

```csharp
[UnsafeAccessor(UnsafeAccessorKind.Method)]
private static extern nint ConstPointer(DisplayModeDescription mode);

static FieldInfo? IdentityMetadata()
    => typeof(PlugIn).GetField("m_id", BindingFlags.NonPublic | BindingFlags.Instance);
```
