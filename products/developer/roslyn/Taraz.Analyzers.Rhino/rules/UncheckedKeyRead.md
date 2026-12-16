# [TRZ2032]

A settings read can throw when its key is missing. Use the matching `TryGet` member to handle absence or supply a default where the API accepts one.

`PersistentSettings` stores child settings separately from ordinary values. `ChildKeys` and `TryGetChild` establish that a child exists. `Keys` and `ContainsKey` establish that an ordinary value exists. `ArchivableDictionary.GetEnumValue<T>()` reads the key named by the enum type.

## [01]-[REPORTS]

```csharp
string unit = settings.GetString("unit");
```

```csharp
PersistentSettings? panel = settings.ContainsKey("panel") ? settings.GetChild("panel") : null;
```

## [02]-[KEEPS]

```csharp
string unit = settings.GetString("unit", "mm");
PersistentSettings? panel = settings.TryGetChild("panel", out PersistentSettings found) ? found : null;
```

A read inside a `try` block with an unconditional `KeyNotFoundException` handler also handles the missing key.
