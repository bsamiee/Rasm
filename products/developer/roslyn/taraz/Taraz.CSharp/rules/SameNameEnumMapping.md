# [TRZ3020]

Enum converted to another enum by member name, keep one enum.

Runtime `Type` arguments alone cannot establish a mapping between enums. Searches must select an enum item, and named equality arguments follow their bound parameters.

Switches returning a value from their discard arm give unmatched names a result of their own and stay. Discard arms that throw add none.

Where both enums must stay and Mapperly is referenced, `[MapEnum(EnumMappingStrategy.ByName)]` maps them.

## [01]-[REPORTS]

```csharp
Destination target = Enum.Parse<Destination>(shade.ToString());
```

## [02]-[KEEPS]

```csharp
Source same = Enum.Parse<Source>(shade.ToString());

Destination known = shade switch { Source.Light => Destination.Light, Source.Dark => Destination.Dark, _ => Destination.Light };
```
