# [TRZ1012]

`Map` then `Flatten`, call `Bind`.

Proposed `Bind` calls must resolve to a LanguageExt method with the original result type. Calls with a competing extension or an incompatible delegate stay, as no `Bind` replaces them.

## [01]-[REPORTS]

```csharp
internal static Option<int> Found(Option<string> key) => key.Map(static held => Find(held)).Flatten();
```

## [02]-[KEEPS]

```csharp
internal static Seq<int> Indexed(Seq<int> counts) => counts.Map(static (count, index) => Seq(count, index)).Flatten();
```
