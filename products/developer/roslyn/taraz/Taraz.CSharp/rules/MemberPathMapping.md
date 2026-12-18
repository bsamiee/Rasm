# [TRZ1301]

Mapping method returns a source member path, map the property.

Every segment of the projected path must participate in mapping. An ignored intermediate member can require an explicit conversion.

Applying the fix writes `[MapProperty(nameof(@Entry.Label.Value), nameof(Row.Text))]`, where `@` makes Mapperly read the full path. It also removes a private projection that nothing else names.

## [01]-[REPORTS]

```csharp
internal sealed record Name(string Value);
internal sealed record Entry(Name Label);
internal sealed record Row(string Text);

[Mapper(AutoUserMappings = false)]
internal static partial class Listing {
    [MapPropertyFromSource(nameof(Row.Text), Use = nameof(Project))]
    internal static partial Row Map(Entry source);

    private static string Project(Entry source) => source.Label.Value;
}
```

## [02]-[KEEPS]

```csharp
internal sealed record Name(string Value);
internal sealed record Entry(Name? Label);
internal sealed record Row(string Text);

[Mapper(AutoUserMappings = false)]
internal static partial class Listing {
    [MapPropertyFromSource(nameof(Row.Text), Use = nameof(Project))]
    internal static partial Row Map(Entry source);

    private static string Project(Entry source) => source.Label!.Value;
}
```
