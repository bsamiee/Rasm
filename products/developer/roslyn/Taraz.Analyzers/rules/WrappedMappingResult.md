# [TRZ1302]

Mapping method builds or unwraps a result, map success types.

The rule distinguishes running an effect from inspecting it. It follows the synchronous, asynchronous, safe and unsafe runners on the effect types.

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
