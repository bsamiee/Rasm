# [TRZ2032]

Settings reads can throw on a missing key. Use matching `TryGet` members for absence, or supply a default where the API accepts one.

`PersistentSettings` stores child settings separately from ordinary values. `ChildKeys` and `TryGetChild` establish that a child exists, and `Keys` establishes that an ordinary value exists. `ArchivableDictionary` takes `Keys` and `ContainsKey`, and its `GetEnumValue<T>()` reads the key named by the enum type.

Deleting the key or clearing the store after the test makes the read unchecked again.

## [01]-[REPORTS]

```csharp
string unit = settings.GetString("unit");
```

```csharp
PersistentSettings? panel = settings.Keys.Contains("panel") ? settings.GetChild("panel") : null;
```

## [02]-[KEEPS]

```csharp
string unit = settings.GetString("unit", "mm");
PersistentSettings? panel = settings.TryGetChild("panel", out PersistentSettings found) ? found : null;
```

Reads inside a `try` block with an unconditional handler of `KeyNotFoundException` or a base type of it, `Exception` included, handle missing keys.
