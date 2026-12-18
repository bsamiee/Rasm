# [TRZ3135]

Enum converted to an integer type narrower than its values, read its underlying type.

Generic code reports where callers in another assembly choose the enum. Members reading the underlying type are left alone.

## [01]-[REPORTS]

```csharp
public static class Flags {
    public static long Number<T>(T value) where T : struct, Enum => Convert.ToInt64(value, CultureInfo.InvariantCulture);
}
```

## [02]-[KEEPS]

```csharp
public static class Flags {
    public static decimal Number<T>(T value) where T : struct, Enum => value.GetTypeCode() is TypeCode.UInt64
        ? Convert.ToUInt64(value, CultureInfo.InvariantCulture)
        : Convert.ToInt64(value, CultureInfo.InvariantCulture);
}
```
