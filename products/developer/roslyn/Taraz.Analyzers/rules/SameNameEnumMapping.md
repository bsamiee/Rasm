# [TRZ3020]

Enum converted to another enum by member name, map by strategy.

A runtime Type argument alone cannot establish a mapping between two enums. A search must select an enum item, and named equality arguments follow their bound parameters.

## [01]-[REPORTS]

```csharp
Destination target = Enum.Parse<Destination>(shade.ToString());
```

## [02]-[KEEPS]

```csharp
Source same = Enum.Parse<Source>(shade.ToString());
```
