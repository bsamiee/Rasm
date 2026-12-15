# [TRZ1301]

Mapping method returns a source member path, map the property.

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
