# [TRZ2312]

Persistent data is a tree of paths. `AllItems`, `AllPears`, `NonNullItems`, and `NonNullPears` list its content without paths, and `Garden` builds a tree with one path from a list. Assigning that tree to the parameter its items came from drops each branch a user stored.

Edit the tree with `ConvertPears` or `WithSite` to keep paths, nulls, and metadata. Call `Flatten` where one path is wanted. Findings cover lists mapped item by item. Code that reads `PathCount`, `Paths`, or `Twigs`, or that filters, joins, or sorts items, is not reported.

## [01]-[REPORTS]

```csharp
parameter.PersistentData = Garden.TreeFromPears(parameter.PersistentData.AllPears.Select(Doubled));
```

## [02]-[KEEPS]

```csharp
parameter.PersistentData = parameter.PersistentData.ConvertPears(Doubled);
```

```csharp
parameter.PersistentData = parameter.PersistentData.Flatten();
```
