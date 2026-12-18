# [TRZ1303]

Explicit property mapping repeats its mapper's naming strategy.

Roslyn resolves the attribute constructor and argument order. Automatic mapping requires a readable source and a target that is writable or set through a constructor parameter. Constructor parameters match without regard to case, so a source with names differing by case alone stays silent.

## [01]-[REPORTS]

```csharp
internal sealed record Profile(string Name);
internal sealed record ProfileDto(string Name);

[Mapper]
internal static partial class ProfileMapper {
    [MapProperty(nameof(Profile.Name), nameof(ProfileDto.Name))]
    public static partial ProfileDto ToDto(Profile profile);
}
```

## [02]-[KEEPS]

```csharp
internal sealed class Profile {
    public decimal Amount { get; set; }
}

internal sealed class ProfileDto {
    public string Amount { get; set; } = "";
}

[Mapper]
internal static partial class ProfileMapper {
    [MapProperty(nameof(Profile.Amount), nameof(ProfileDto.Amount), StringFormat = "N2")]
    public static partial ProfileDto ToDto(Profile profile);
}
```
