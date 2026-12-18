# [TRZ1302]

Mapping method holds a failure, map success types.

Each wrapped return type, wrapped parameter type, runner, unwrapping call, and thrown exception reports at its own location. Inspecting an effect without running it stays silent.

Projects without LanguageExt receive findings for thrown exceptions alone, with advice to validate the source before the mapping.

## [01]-[REPORTS]

```csharp
internal sealed record Item(int Count);
internal sealed record ItemDto(int Count);

[Mapper]
internal static partial class ItemMapper {
    public static partial Fin<ItemDto> ToDto(Fin<Item> item);
}
```

## [02]-[KEEPS]

```csharp
internal sealed record Item(int Count);
internal sealed record ItemDto(int Count);

[Mapper]
internal static partial class ItemMapper {
    public static partial ItemDto ToDto(Item item);

    [UserMapping(Ignore = true)]
    public static Fin<ItemDto> Lifted(Fin<Item> item) => item.Map(ToDto);
}
```
