# [TRZ1012]

`Map` then `Flatten`, call `Bind`.

## [01]-[REPORTS]

```csharp
internal static Option<int> Found(Option<string> key) => key.Map(static held => Find(held)).Flatten();
```

## [02]-[KEEPS]

```csharp
internal static Seq<int> Indexed(Seq<int> counts) => counts.Map(static (count, index) => Seq(count, index)).Flatten();
```
