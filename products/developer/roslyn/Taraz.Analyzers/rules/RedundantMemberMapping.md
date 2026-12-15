# [TRZ1303]

Explicit property mapping repeats its mapper's naming strategy.

## [01]-[REPORTS]

```csharp
internal sealed class Profile {
    public string Name { get; set; } = "";
}

internal sealed class ProfileDto {
    public string Name { get; set; } = "";
}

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
