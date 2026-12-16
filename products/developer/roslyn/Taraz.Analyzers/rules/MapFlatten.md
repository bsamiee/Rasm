# [TRZ1012]

`Map` then `Flatten`, call `Bind`.

The proposed `Bind` must resolve to a LanguageExt method with the original result type. A competing extension or an incompatible delegate can prevent that binding.

## [01]-[REPORTS]

```csharp
internal static Option<int> Found(Option<string> key) => key.Map(static held => Find(held)).Flatten();
```

## [02]-[KEEPS]

```csharp
internal static Seq<int> Indexed(Seq<int> counts) => counts.Map(static (count, index) => Seq(count, index)).Flatten();
```
